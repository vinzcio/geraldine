import AppKit
import Combine
import Foundation

/// Connects local coding-assistant sign-ins and keeps remaining-usage snapshots
/// for the menu-bar popover. Disabled providers stay disconnected and do no I/O.
@MainActor
final class AIUsageMonitor: ObservableObject {
    @Published private(set) var snapshots: [AIUsageIdentity: AIUsageSnapshot]
    @Published private(set) var accounts: [AIUsageAccount]
    @Published private(set) var lastRefresh: Date?
    @Published private(set) var isRefreshing = false

    private let defaults: UserDefaults
    private let transport: any AIUsageTransporting
    private let now: () -> Date
    private let userHome: URL
    private let fetchUsage: UsageFetching
    private var tasks: [AIUsageIdentity: Task<Void, Never>] = [:]
    private var completedAt: [AIUsageIdentity: Date] = [:]
    private var pending = Set<AIUsageIdentity>()
    private var generations: [AIUsageIdentity: UUID] = [:]
    private var saved: [AIUsageIdentity: AIUsageSnapshot] = [:]
    private var timer: Timer?
    private var discoveryTask: Task<Void, Never>?

    typealias UsageFetching = @Sendable (AIUsageIdentity, Date) async -> AIUsageSnapshot

    static let cacheKey = "geraldine.aiUsage.snapshots"
    static let accountsKey = "geraldine.aiUsage.accounts"
    static let connectedKey = "geraldine.aiUsage.connected"
    nonisolated static let refreshInterval: TimeInterval = 5 * 60
    nonisolated static let stalenessCheckInterval: TimeInterval = 60

    init(defaults: UserDefaults = .standard,
         transport: any AIUsageTransporting = URLSessionAIUsageTransport(),
         now: @escaping () -> Date = Date.init,
         userHome: URL = FileManager.default.homeDirectoryForCurrentUser,
         fetchUsage: UsageFetching? = nil) {
        self.defaults = defaults
        self.transport = transport
        self.now = now
        self.userHome = userHome
        self.fetchUsage = fetchUsage ?? { identity, date in
            await AIUsageFetcher.fetch(identity, transport: transport, now: date, homeDirectory: userHome)
        }
        saved = UsageCache.load([AIUsageIdentity: AIUsageSnapshot].self, defaults: defaults, key: Self.cacheKey) ?? [:]
        accounts = UsageCache.load([AIUsageAccount].self, defaults: defaults, key: Self.accountsKey)
            ?? AICodingProvider.allCases.map { AIUsageAccount(identity: AIUsageIdentity($0), name: "Personal") }
        snapshots = [:]
        restoreConnections()
        rediscoverAccounts()
    }

    func snapshot(for provider: AICodingProvider) -> AIUsageSnapshot { snapshot(for: AIUsageIdentity(provider)) }
    func snapshot(for identity: AIUsageIdentity) -> AIUsageSnapshot { snapshots[identity] ?? .disconnected(identity.provider) }
    func isConnected(_ provider: AICodingProvider) -> Bool { isConnected(AIUsageIdentity(provider)) }
    func isConnected(_ identity: AIUsageIdentity) -> Bool { snapshot(for: identity).status.isConnected }

    func tileName(for identity: AIUsageIdentity) -> String {
        hasSeveralAccounts(identity.provider) ? accountName(for: identity) : identity.provider.title
    }

    func displayName(for identity: AIUsageIdentity) -> String {
        hasSeveralAccounts(identity.provider) ? "\(identity.provider.title) · \(accountName(for: identity))" : identity.provider.title
    }

    private func hasSeveralAccounts(_ provider: AICodingProvider) -> Bool {
        accounts.reduce(0) { $0 + ($1.identity.provider == provider ? 1 : 0) } > 1
    }

    private func accountName(for identity: AIUsageIdentity) -> String {
        accounts.first { $0.identity == identity }?.name ?? identity.folderName ?? identity.provider.title
    }

    private func rediscoverAccounts() {
        guard discoveryTask == nil else { return }
        let userHome = userHome
        discoveryTask = Task { [weak self] in
            let found = await Task.detached(priority: .utility) {
                AIUsageAccountDiscovery.accounts(userHome: userHome)
            }.value
            guard let self else { return }
            self.discoveryTask = nil
            guard !Task.isCancelled else { return }
            if self.accounts != found { self.accounts = found }
            UsageCache.save(found, defaults: self.defaults, key: Self.accountsKey)
        }
    }

    func start() {
        guard timer == nil else { return }
        refreshIfStale()
        let timer = Timer(timeInterval: Self.stalenessCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshIfStale() }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        tasks.values.forEach { $0.cancel() }
        generations.removeAll()
        pending.removeAll()
        discoveryTask?.cancel()
        isRefreshing = false
    }

    func isRefreshing(_ identity: AIUsageIdentity) -> Bool {
        tasks[identity].map { !$0.isCancelled } ?? false
    }

    func refreshIfStale() {
        rediscoverAccounts()
        let date = now()
        enqueue(connectedIdentities().filter { identity in
            let last = completedAt[identity] ?? snapshots[identity]?.fetchedAt
            return last.map { date.timeIntervalSince($0) >= Self.refreshInterval } ?? true
        })
    }

    func refreshConnected() {
        let identities = connectedIdentities()
        guard !identities.isEmpty else { return }
        rediscoverAccounts()
        enqueue(identities)
    }

    func connect(_ provider: AICodingProvider) { connect(AIUsageIdentity(provider)) }

    func connect(_ identity: AIUsageIdentity) {
        markConnected(identity)
        enqueue([identity])
    }

    func disconnect(_ provider: AICodingProvider) { disconnect(AIUsageIdentity(provider)) }

    func disconnect(_ identity: AIUsageIdentity) {
        persistConnected(identity, connected: false)
        generations[identity] = nil
        snapshots[identity] = .disconnected(identity.provider)
        NotificationCenter.default.post(name: .aiUsageConnectionDidChange, object: identity.provider)
    }

    private func markConnected(_ identity: AIUsageIdentity) {
        persistConnected(identity, connected: true)
        markLoadingIfEmpty(identity)
        NotificationCenter.default.post(name: .aiUsageConnectionDidChange, object: identity.provider)
    }

    func syncShownProviders(_ shown: Set<AICodingProvider>) {
        syncShownIdentities(Set(shown.map { AIUsageIdentity($0) }))
    }

    func syncShownIdentities(_ shown: Set<AIUsageIdentity>) {
        var toConnect: [AIUsageIdentity] = []
        for identity in Set(accounts.map(\.identity) + snapshots.keys + shown) {
            let shouldConnect = shown.contains(identity)
            if shouldConnect && !isConnected(identity) {
                markConnected(identity)
                toConnect.append(identity)
            } else if !shouldConnect && isConnected(identity) {
                disconnect(identity)
            }
        }
        if !toConnect.isEmpty { enqueue(toConnect) }
    }

    func openSignIn(for provider: AICodingProvider) {
        for name in provider.applicationNames {
            let url = URL(fileURLWithPath: "/Applications/\(name).app")
            if FileManager.default.fileExists(atPath: url.path) {
                NSWorkspace.shared.open(url)
                return
            }
        }
        NSWorkspace.shared.open(provider.fallbackURL)
    }

    private func restoreConnections() {
        for id in Set(defaults.stringArray(forKey: Self.connectedKey) ?? []) {
            guard let identity = AIUsageIdentity.from(widgetID: "ai." + id) else { continue }
            snapshots[identity] = cachedSnapshot(identity) ?? .loading(identity.provider)
        }
    }

    private func persistConnected(_ identity: AIUsageIdentity, connected: Bool) {
        var stored = Set(defaults.stringArray(forKey: Self.connectedKey) ?? [])
        if connected { stored.insert(identity.id) } else { stored.remove(identity.id) }
        defaults.set(stored.sorted(), forKey: Self.connectedKey)
    }

    private func connectedIdentities() -> [AIUsageIdentity] {
        Set(accounts.map(\.identity) + snapshots.keys).filter { isConnected($0) }.sorted { $0.id < $1.id }
    }

    private func cachedSnapshot(_ identity: AIUsageIdentity) -> AIUsageSnapshot? {
        guard var cached = saved[identity] else { return nil }
        let hadWindows = !cached.windows.isEmpty
        cached.windows.removeAll { $0.resetsAt.map { $0 <= now() } ?? false }
        return (hadWindows && cached.windows.isEmpty) ? nil : cached
    }

    private func markLoadingIfEmpty(_ identity: AIUsageIdentity) {
        let current = snapshots[identity]?.hasDisplayableUsage == true ? snapshots[identity] : cachedSnapshot(identity)
        snapshots[identity] = (current?.hasDisplayableUsage == true)
            ? current!
            : .loading(identity.provider, preserving: current)
    }

    /// Retains non-expired windows from the previous snapshot when a refresh errors.
    private func keepingLastValues(_ fresh: AIUsageSnapshot, over current: AIUsageSnapshot?) -> AIUsageSnapshot {
        guard case .error(let message) = fresh.status, fresh.windows.isEmpty, let current else { return fresh }
        let date = now()
        var kept = AIUsageSnapshot.failed(fresh.provider, message: message, preserving: current)
        kept.windows.removeAll { $0.resetsAt.map { $0 <= date } ?? false }
        return kept.windows.isEmpty ? fresh : kept
    }

    private func enqueue(_ identities: [AIUsageIdentity]) {
        for identity in identities where isConnected(identity) {
            guard tasks[identity] == nil else {
                if tasks[identity]?.isCancelled == true || generations[identity] == nil { pending.insert(identity) }
                continue
            }
            let generation = UUID()
            generations[identity] = generation
            let date = now()
            markLoadingIfEmpty(identity)
            isRefreshing = true
            tasks[identity] = Task { [weak self, fetchUsage] in
                let snapshot = await fetchUsage(identity, date)
                guard let self else { return }
                self.tasks[identity] = nil
                if !Task.isCancelled, self.generations[identity] == generation, self.isConnected(identity) {
                    let kept = self.keepingLastValues(snapshot, over: self.snapshots[identity])
                    self.snapshots[identity] = kept
                    let finished = self.now()
                    self.completedAt[identity] = finished
                    self.lastRefresh = finished
                    self.saved[identity] = kept.fetchedAt == nil ? nil : kept
                    UsageCache.save(self.saved, defaults: self.defaults, key: Self.cacheKey)
                }
                self.isRefreshing = self.tasks.values.contains { !$0.isCancelled }
                if self.pending.remove(identity) != nil, self.isConnected(identity) { self.enqueue([identity]) }
            }
        }
    }
}

extension Notification.Name {
    static let aiUsageConnectionDidChange = Notification.Name("geraldine.aiUsage.connectionDidChange")
}
