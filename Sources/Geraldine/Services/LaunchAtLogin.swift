import Foundation
import GeraldineControl
import ServiceManagement

/// Thin seam around `SMAppService` so registration, unregistration, and one-time
/// migration of the early-login agent can be tested without touching launchd.
struct LoginServiceBackend: Sendable {
    var status: @Sendable () -> SMAppService.Status
    var register: @Sendable () throws -> Void
    var unregister: @Sendable () throws -> Void

    static let liveMainApp = LoginServiceBackend(
        status: { SMAppService.mainApp.status },
        register: { try SMAppService.mainApp.register() },
        unregister: { try SMAppService.mainApp.unregister() }
    )

    static func liveEarlyLoginAgent(in bundle: Bundle = .main) -> LoginServiceBackend? {
        guard let plistName = LaunchAtLogin.earlyLoginAgentPlistName(in: bundle) else { return nil }
        return LoginServiceBackend(
            status: { SMAppService.agent(plistName: plistName).status },
            register: { try SMAppService.agent(plistName: plistName).register() },
            unregister: { try SMAppService.agent(plistName: plistName).unregister() }
        )
    }
}

/// Coordinates the main login item with the bundled LaunchEvents agent.
/// The login item remains the source of truth for `launchAtLogin` and the fallback.
final class LaunchAtLoginCoordinator: @unchecked Sendable {
    private let lock = NSLock()
    private let mainApp: LoginServiceBackend
    private let earlyAgent: LoginServiceBackend?
    let cache: LaunchAtLoginStatusCache

    init(
        mainApp: LoginServiceBackend = .liveMainApp,
        earlyAgent: LoginServiceBackend? = LoginServiceBackend.liveEarlyLoginAgent(),
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.mainApp = mainApp
        self.earlyAgent = earlyAgent
        self.cache = LaunchAtLoginStatusCache(readStatus: { mainApp.status() == .enabled }, now: now)
    }

    @discardableResult
    func set(_ enabled: Bool) -> Bool {
        lock.withLock {
            defer { _ = cache.query() } // Re-read even on failure (e.g. requiresApproval).
            do {
                if enabled {
                    if mainApp.status() != .enabled { try mainApp.register() }
                    if let earlyAgent, earlyAgent.status() == .notRegistered {
                        try? earlyAgent.register()
                    }
                } else {
                    if mainApp.status() != .notRegistered { try mainApp.unregister() }
                    unregisterEarlyLoginAgentLocked()
                }
                return true
            } catch {
                return false
            }
        }
    }

    func unregisterEarlyLoginAgent() {
        lock.withLock { unregisterEarlyLoginAgentLocked() }
    }

    /// Registers the early-login agent once on existing installs where launch at login
    /// is already on, without overriding a user who disabled it in System Settings
    /// (`requiresApproval`). If the login item was removed outside Geraldine, unregisters
    /// an active early-login agent so off stays off.
    func reconcileEarlyLoginAgent(mainAppEnabled: Bool? = nil) {
        lock.withLock {
            guard let earlyAgent else { return }
            let enabled = mainAppEnabled ?? cache.query()
            let agentStatus = earlyAgent.status()
            if enabled {
                if agentStatus == .notRegistered {
                    try? earlyAgent.register()
                }
            } else if agentStatus == .enabled {
                try? earlyAgent.unregister()
            }
        }
    }

    private func unregisterEarlyLoginAgentLocked() {
        guard let earlyAgent else { return }
        let status = earlyAgent.status()
        guard status != .notRegistered, status != .notFound else { return }
        try? earlyAgent.unregister()
    }
}

/// Launch-at-login state backed by a single-flight, ticket-ordered cache so the
/// ~90 ms synchronous `SMAppService.mainApp.status` XPC call never blocks the
/// caller's actor or fans out on cold-start bursts.
enum LaunchAtLogin {
    static let maxAge: TimeInterval = 30
    private static let coordinator = LaunchAtLoginCoordinator()

    static func earlyLoginAgentPlistName(in bundle: Bundle = .main) -> String? {
        guard let bundleID = bundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
              !bundleID.isEmpty else { return nil }
        let plistName = EarlyLoginAgent.agentPlistName(forBundleIdentifier: bundleID)
        let plistURL = bundle.bundleURL
            .appendingPathComponent("Contents/Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent(plistName)
        guard FileManager.default.fileExists(atPath: plistURL.path) else { return nil }
        return plistName
    }

    /// Authoritative: asks macOS now (blocking) and refreshes the cache.
    static var isEnabled: Bool { coordinator.cache.query() }
    /// When the cached answer was obtained, if there is one.
    static var checkedAt: Date? { coordinator.cache.snapshot()?.at }
    /// The cached answer, querying synchronously only when cold.
    static var cachedIsEnabled: Bool { coordinator.cache.cachedValue() ?? coordinator.cache.query() }

    /// Warm answer immediately when `fresh` is false; cold bursts coalesce onto
    /// the active ticket. `fresh: true` forces a new background query.
    static func value(fresh: Bool) async -> Bool { await coordinator.cache.value(fresh: fresh) }

    static func invalidate() { coordinator.cache.invalidate() }

    @discardableResult
    static func set(_ enabled: Bool) -> Bool { coordinator.set(enabled) }

    static func unregisterEarlyLoginAgent() { coordinator.unregisterEarlyLoginAgent() }

    static func reconcileEarlyLoginAgentInBackground(knownMainAppEnabled: Bool? = nil, fresh: Bool = false) {
        Task.detached(priority: .utility) {
            let enabled: Bool
            if let knownMainAppEnabled {
                enabled = knownMainAppEnabled
            } else {
                enabled = await value(fresh: fresh)
            }
            coordinator.reconcileEarlyLoginAgent(mainAppEnabled: enabled)
        }
    }
}

final class LaunchAtLoginStatusCache: @unchecked Sendable {
    private let lock = NSLock()
    private let readStatus: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private var stored: (enabled: Bool, at: Date)?
    private var issued = 0
    private var storedTicket = 0
    private var activeTicket: Int?
    private var waitersByTicket: [Int: [CheckedContinuation<Bool, Never>]] = [:]

    init(
        readStatus: @escaping @Sendable () -> Bool = { SMAppService.mainApp.status == .enabled },
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.readStatus = readStatus
        self.now = now
    }

    func snapshot() -> (enabled: Bool, at: Date)? { lock.withLock { stored } }

    func query() -> Bool {
        let ticket = lock.withLock { issued += 1; return issued }
        let enabled = readStatus()
        complete(ticket: ticket, enabled: enabled)
        return enabled
    }

    func cachedValue() -> Bool? {
        let (result, reval): (Bool?, Int?) = lock.withLock {
            guard let current = stored else { return (nil, nil) }
            let stale = now().timeIntervalSince(current.at) > LaunchAtLogin.maxAge
            return (current.enabled, stale ? startRevalidationLocked() : nil)
        }
        if let reval { dispatch(ticket: reval, qos: .utility) }
        return result
    }

    func value(fresh: Bool) async -> Bool {
        if !fresh, let cached = cachedValue() { return cached }
        return await withCheckedContinuation { continuation in
            enum Action { case immediate(Bool, Int?), launched(Int), coalesced }
            let action: Action = lock.withLock {
                if !fresh, let current = stored {
                    let stale = now().timeIntervalSince(current.at) > LaunchAtLogin.maxAge
                    return .immediate(current.enabled, stale ? startRevalidationLocked() : nil)
                }
                if !fresh, let active = activeTicket, active > storedTicket {
                    waitersByTicket[active, default: []].append(continuation)
                    return .coalesced
                }
                let ticket = issueActiveTicketLocked()
                waitersByTicket[ticket] = [continuation]
                return .launched(ticket)
            }
            switch action {
            case .immediate(let enabled, let reval):
                if let reval { dispatch(ticket: reval, qos: .utility) }
                continuation.resume(returning: enabled)
            case .launched(let ticket):
                dispatch(ticket: ticket, qos: .userInitiated)
            case .coalesced:
                break
            }
        }
    }

    /// Drops the cache, supersedes any in-flight query, moves waiting continuations
    /// to a fresh `.utility` ticket so none can leak, and launches that ticket.
    func invalidate() {
        let ticket: Int = lock.withLock {
            stored = nil
            storedTicket = issued
            let next = issueActiveTicketLocked()
            var moved: [CheckedContinuation<Bool, Never>] = []
            for key in waitersByTicket.keys where key < next {
                if let list = waitersByTicket.removeValue(forKey: key) { moved += list }
            }
            if !moved.isEmpty { waitersByTicket[next] = moved }
            return next
        }
        dispatch(ticket: ticket, qos: .utility)
    }

    private func issueActiveTicketLocked() -> Int {
        issued += 1
        activeTicket = issued
        return issued
    }

    private func startRevalidationLocked() -> Int? {
        if let active = activeTicket, active > storedTicket { return nil }
        return issueActiveTicketLocked()
    }

    private func dispatch(ticket: Int, qos: DispatchQoS.QoSClass) {
        DispatchQueue.global(qos: qos).async { [self] in
            complete(ticket: ticket, enabled: readStatus())
        }
    }

    private func complete(ticket: Int, enabled: Bool) {
        let waiters: [CheckedContinuation<Bool, Never>] = lock.withLock {
            if ticket > storedTicket {
                stored = (enabled, now())
                storedTicket = ticket
            }
            if let active = activeTicket, active <= ticket { activeTicket = nil }
            var ready: [CheckedContinuation<Bool, Never>] = []
            for key in waitersByTicket.keys where key <= ticket {
                if let list = waitersByTicket.removeValue(forKey: key) { ready += list }
            }
            return ready
        }
        for waiter in waiters { waiter.resume(returning: enabled) }
    }
}
