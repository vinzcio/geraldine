import AppKit
import Foundation
import IOKit.ps
import IOKit.pwr_mgt

enum KeepAwakeDuration: String, CaseIterable, Identifiable {
    case tenMinutes, thirtyMinutes, oneHour, twoHours, fourHours, eightHours, twelveHours, indefinitely

    var id: String { rawValue }

    private var spec: (seconds: TimeInterval?, label: String, shortLabel: String) {
        switch self {
        case .tenMinutes:    return (10 * 60, "10 Minutes", "10m")
        case .thirtyMinutes: return (30 * 60, "30 Minutes", "30m")
        case .oneHour:       return (60 * 60, "1 Hour", "1h")
        case .twoHours:      return (2 * 60 * 60, "2 Hours", "2h")
        case .fourHours:     return (4 * 60 * 60, "4 Hours", "4h")
        case .eightHours:    return (8 * 60 * 60, "8 Hours", "8h")
        case .twelveHours:   return (12 * 60 * 60, "12 Hours", "12h")
        case .indefinitely:  return (nil, "Indefinitely", "∞")
        }
    }

    var seconds: TimeInterval? { spec.seconds }
    var label: String { spec.label }
    var shortLabel: String { spec.shortLabel }

    static func matching(seconds: TimeInterval?) -> KeepAwakeDuration? {
        guard let seconds else { return .indefinitely }
        return allCases.first { option in option.seconds.map { abs($0 - seconds) < 0.5 } ?? false }
    }
}

/// A running Keep Awake session carried across a relaunch.
struct KeepAwakeSessionHandoff: Codable, Equatable {
    var activeSince: Date
    var activeUntil: Date?
    var wasPaused: Bool
    var stayActivePulseUptime: TimeInterval?
    var stayActiveLastUserInput: Date?
}

@MainActor
final class KeepAwakeController: ObservableObject {
    private enum DefaultsKey {
        static let defaultDuration = "keepAwake.defaultDuration"
        static let allowDisplaySleep = "keepAwake.allowDisplaySleep"
        static let deactivateOnBattery = "keepAwake.deactivateOnBattery"
        static let pauseWhenScreenLocked = "keepAwake.pauseWhenScreenLocked"
        static let simulateIdleActivity = "keepAwake.simulateIdleActivity"
        static let idleActivityDelayMinutes = "keepAwake.idleActivityDelayMinutes"
        /// The running session's start and end; absent while Keep Awake is off.
        static let session = "keepAwake.session"
    }

    @Published private(set) var isActive = false
    @Published private(set) var isPaused = false
    @Published private(set) var pauseReason: String?
    @Published private(set) var activeUntil: Date? { didSet { saveSession() } }
    @Published private(set) var remaining: TimeInterval?
    @Published private(set) var lastError: String?
    @Published private(set) var idleActivityPhase: IdleActivitySimulationPhase = .off
    @Published private(set) var idleActivityLastPulse: Date?
    @Published private(set) var idleActivityLastUserInput: Date?
    @Published private(set) var idleActivityError: String?

    @Published var defaultDuration: KeepAwakeDuration {
        didSet { defaults.set(defaultDuration.rawValue, forKey: DefaultsKey.defaultDuration) }
    }
    @Published var allowDisplaySleep: Bool {
        didSet { defaults.set(allowDisplaySleep, forKey: DefaultsKey.allowDisplaySleep); refreshAssertions() }
    }
    @Published var deactivateOnBattery: Bool {
        didSet {
            defaults.set(deactivateOnBattery, forKey: DefaultsKey.deactivateOnBattery)
            if deactivateOnBattery { handlePowerSourceChange() }
        }
    }
    @Published var pauseWhenScreenLocked: Bool {
        didSet {
            defaults.set(pauseWhenScreenLocked, forKey: DefaultsKey.pauseWhenScreenLocked)
            if !pauseWhenScreenLocked, isPaused, pauseReason == Self.screenLockPauseReason {
                resumeFromPolicyPause()
            }
        }
    }
    @Published var simulateIdleActivity: Bool {
        didSet { defaults.set(simulateIdleActivity, forKey: DefaultsKey.simulateIdleActivity); applyIdleActivitySimulation() }
    }
    @Published var idleActivityDelayMinutes: Int {
        didSet {
            let clamped = Self.clampedIdleActivityDelayMinutes(idleActivityDelayMinutes)
            if idleActivityDelayMinutes != clamped { idleActivityDelayMinutes = clamped; return }
            defaults.set(idleActivityDelayMinutes, forKey: DefaultsKey.idleActivityDelayMinutes)
            applyIdleActivitySimulation()
        }
    }

    private static let screenLockPauseReason = "Screen Locked"
    static let batteryPolicyRefusalMessage = "Keep Awake is off while Deactivate On Battery is enabled."
    static let idleActivityDelayOptions = [1, 2, 5]

    private let defaults: UserDefaults
    private let currentPowerSourceIsBattery: () -> Bool
    private let idleActivitySimulator: IdleActivitySimulationService
    private let createPowerAssertion: @MainActor (CFString, IOPMAssertionLevel, CFString, inout IOPMAssertionID) -> IOReturn
    private let releasePowerAssertion: @MainActor (IOPMAssertionID) -> IOReturn
    private var activeSince: Date? { didSet { saveSession() } }
    private var savesSession = true
    private var idleAssertion: IOPMAssertionID = 0
    private var displayAssertion: IOPMAssertionID = 0
    private var expirationTimer: Timer?
    /// Regenerated whenever expiration ownership changes so a stale timer callback is inert.
    private(set) var expirationSessionToken = UUID()
    private var ticker: Timer?
    private var powerSourceRunLoopSource: CFRunLoopSource?
    private var workspaceObservers: [NSObjectProtocol] = []

    init(defaults: UserDefaults = .standard,
         currentPowerSourceIsBattery: @escaping () -> Bool = KeepAwakeController.isOnBatteryPower,
         idleActivitySimulator: IdleActivitySimulationService? = nil,
         createAssertion: @escaping @MainActor (CFString, IOPMAssertionLevel, CFString, inout IOPMAssertionID) -> IOReturn = { type, level, name, id in
             IOPMAssertionCreateWithName(type, level, name, &id)
         },
         releaseAssertion: @escaping @MainActor (IOPMAssertionID) -> IOReturn = { IOPMAssertionRelease($0) }) {
        self.defaults = defaults
        self.currentPowerSourceIsBattery = currentPowerSourceIsBattery
        self.idleActivitySimulator = idleActivitySimulator ?? IdleActivitySimulationService()
        createPowerAssertion = createAssertion
        releasePowerAssertion = releaseAssertion

        let rawDuration = defaults.string(forKey: DefaultsKey.defaultDuration) ?? KeepAwakeDuration.oneHour.rawValue
        defaultDuration = KeepAwakeDuration(rawValue: rawDuration) ?? .oneHour
        allowDisplaySleep = defaults.bool(forKey: DefaultsKey.allowDisplaySleep)
        deactivateOnBattery = defaults.bool(forKey: DefaultsKey.deactivateOnBattery)
        pauseWhenScreenLocked = defaults.bool(forKey: DefaultsKey.pauseWhenScreenLocked)
        simulateIdleActivity = defaults.bool(forKey: DefaultsKey.simulateIdleActivity)
        let rawIdleDelay = defaults.object(forKey: DefaultsKey.idleActivityDelayMinutes) as? Int ?? 2
        idleActivityDelayMinutes = Self.clampedIdleActivityDelayMinutes(rawIdleDelay)
        defaults.set(idleActivityDelayMinutes, forKey: DefaultsKey.idleActivityDelayMinutes)

        installPowerSourceObserver()
        installWorkspaceObservers()
        configureIdleActivitySimulator()
        applyIdleActivitySimulation()
    }

    var statusLine: String {
        guard isActive else { return "Off" }
        if isPaused, let pauseReason { return "Paused · \(pauseReason)" }
        if let remaining { return "On · \(Self.durationString(remaining)) Left" }
        return "On · Indefinitely"
    }

    var endTimeLine: String {
        activeUntil.map { "Until \($0.formatted(date: .omitted, time: .shortened))" } ?? "No Scheduled End"
    }

    var idleActivityStatusLine: String {
        guard simulateIdleActivity else { return "Off" }
        guard isActive else { return "Starts With Keep Awake" }
        if isPaused { return "Paused · \(pauseReason ?? "Keep Awake Paused")" }
        switch idleActivityPhase {
        case .off:                return "Starting"
        case .waiting:            return "On · Waiting \(idleActivityDelayLabel)"
        case .pulsing:            return "On · Simulating Activity"
        case .needsAccessibility: return "Needs Accessibility"
        case .failed:             return idleActivityError ?? "Unavailable"
        }
    }

    var idleActivityDelay: TimeInterval { TimeInterval(idleActivityDelayMinutes * 60) }
    var idleActivityDelayLabel: String { "\(idleActivityDelayMinutes)m" }
    var idleActivityNeedsAccessibility: Bool { simulateIdleActivity && idleActivityPhase == .needsAccessibility }

    var progressFraction: Double? {
        guard isActive, let activeSince, let activeUntil, let remaining else { return nil }
        let total = activeUntil.timeIntervalSince(activeSince)
        guard total > 0 else { return nil }
        return min(1, max(0, 1 - remaining / total))
    }

    var activeDuration: TimeInterval? {
        guard isActive, let activeSince, let activeUntil else { return nil }
        return max(0, activeUntil.timeIntervalSince(activeSince))
    }

    var activeDurationOption: KeepAwakeDuration? {
        isActive ? KeepAwakeDuration.matching(seconds: activeDuration) : nil
    }

    func activateDefault() { activate(duration: defaultDuration.seconds) }
    func activate(option: KeepAwakeDuration) { activate(duration: option.seconds) }

    func selectDuration(_ option: KeepAwakeDuration) {
        defaultDuration = option
        if isActive { activate(option: option) }
    }

    func activate(duration: TimeInterval?) {
        if deactivateOnBattery, currentPowerSourceIsBattery() {
            if isActive { endSession() }
            lastError = Self.batteryPolicyRefusalMessage
            return
        }
        let now = Date()
        startSession(since: now, until: duration.map { now.addingTimeInterval(max(1, $0)) }, paused: false)
        applyIdleActivitySimulation()
    }

    func extend(by seconds: TimeInterval) {
        guard isActive, seconds > 0, let current = activeUntil else { return }
        activeUntil = current.addingTimeInterval(seconds)
        updateRemaining()
        scheduleExpirationTimer()
    }

    func deactivate() {
        endSession()
        lastError = nil
    }

    func relaunchHandoff() -> KeepAwakeSessionHandoff? {
        guard isActive, let activeSince else { return nil }
        return KeepAwakeSessionHandoff(
            activeSince: activeSince,
            activeUntil: activeUntil,
            wasPaused: isPaused,
            stayActivePulseUptime: idleActivityShouldRun ? idleActivitySimulator.pulsingSinceUptime : nil,
            stayActiveLastUserInput: idleActivityShouldRun ? idleActivityLastUserInput : nil
        )
    }

    /// Continues a session interrupted by an update relaunch with its original start/end.
    @discardableResult
    func resume(_ handoff: KeepAwakeSessionHandoff,
                now: Date = Date(),
                sessionIsOnConsole: Bool = KeepAwakeController.currentSessionIsOnConsole()) -> Bool {
        guard !isActive else { return false }
        if let until = handoff.activeUntil, until.timeIntervalSince(now) < 1 { return false }
        if deactivateOnBattery, currentPowerSourceIsBattery() {
            lastError = Self.batteryPolicyRefusalMessage
            return false
        }
        let staysPaused = handoff.wasPaused && pauseWhenScreenLocked && !sessionIsOnConsole
        startSession(since: min(handoff.activeSince, now), until: handoff.activeUntil, paused: staysPaused)
        guard isActive else { return false }
        if idleActivityShouldRun, !handoff.wasPaused {
            idleActivitySimulator.start(idleDelay: idleActivityDelay,
                                        resumingPulseAt: handoff.stayActivePulseUptime,
                                        lastUserInput: handoff.stayActiveLastUserInput)
        } else {
            applyIdleActivitySimulation()
        }
        return true
    }

    /// Continues a session that a power cut, restart, or crash cut short. Turning Keep Awake off,
    /// running out of time, and quitting Geraldine clear the saved session, so those stay off.
    @discardableResult
    func resumeInterruptedSession(now: Date = Date(),
                                  sessionIsOnConsole: Bool = KeepAwakeController.currentSessionIsOnConsole()) -> Bool {
        guard !isActive, let saved = defaults.dictionary(forKey: DefaultsKey.session) as? [String: Date],
              let since = saved["since"] else { return false }
        // `wasPaused` leaves pausing to the screen-lock policy and starts Stay Active on its normal delay.
        let session = KeepAwakeSessionHandoff(activeSince: since, activeUntil: saved["until"], wasPaused: true)
        if resume(session, now: now, sessionIsOnConsole: sessionIsOnConsole) { return true }
        defaults.removeObject(forKey: DefaultsKey.session)
        return false
    }

    private func saveSession() {
        guard savesSession else { return }
        guard let activeSince else { return defaults.removeObject(forKey: DefaultsKey.session) }
        var session = ["since": activeSince]
        session["until"] = activeUntil
        defaults.set(session, forKey: DefaultsKey.session)
    }

    private func startSession(since: Date, until: Date?, paused: Bool) {
        lastError = nil
        isActive = true
        isPaused = paused
        pauseReason = paused ? Self.screenLockPauseReason : nil
        activeSince = since
        activeUntil = until
        updateRemaining()
        scheduleExpirationTimer()
        startTicker()
        refreshAssertions()
    }

    nonisolated static func currentSessionIsOnConsole() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return session[kCGSessionOnConsoleKey as String] as? Bool ?? true
    }

    private func endSession() {
        isActive = false
        isPaused = false
        pauseReason = nil
        activeSince = nil
        activeUntil = nil
        remaining = nil
        invalidateExpirationTimer()
        ticker?.invalidate()
        ticker = nil
        releaseAssertions()
        applyIdleActivitySimulation()
    }

    func toggle() { isActive ? deactivate() : activateDefault() }

    /// `keepingSession` leaves the session saved for the next launch instead of ending it with the app.
    func shutdown(keepingSession: Bool = false) {
        savesSession = !keepingSession
        deactivate()
        idleActivitySimulator.stop()
        if let powerSourceRunLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), powerSourceRunLoopSource, .defaultMode)
            self.powerSourceRunLoopSource = nil
        }
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { center.removeObserver($0) }
        workspaceObservers.removeAll()
    }

    @discardableResult
    func handle(url: URL) -> Bool {
        guard url.scheme?.lowercased() == "geraldine",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let command = Self.command(from: components) else { return false }
        let parsedDuration = Self.durationOverride(from: components)
        let duration = parsedDuration.wasSpecified ? parsedDuration.seconds : defaultDuration.seconds
        switch command {
        case "activate":   activate(duration: duration)
        case "deactivate": deactivate()
        case "toggle":     isActive ? deactivate() : activate(duration: duration)
        default:           return false
        }
        return true
    }

    func refreshIdleActivityAccess(prompt: Bool = false) {
        if prompt { Permissions.requestAccessibilityAccess() }
        applyIdleActivitySimulation()
    }

    private func configureIdleActivitySimulator() {
        idleActivitySimulator.onSnapshotChange = { [weak self] snapshot in
            Self.deliverMainRunLoopCallback {
                self?.idleActivityPhase = snapshot.phase
                self?.idleActivityLastPulse = snapshot.lastPulse
                self?.idleActivityLastUserInput = snapshot.lastUserInput
                self?.idleActivityError = snapshot.errorMessage
            }
        }
    }

    private var idleActivityShouldRun: Bool { simulateIdleActivity && isActive && !isPaused }

    private func applyIdleActivitySimulation() {
        if idleActivityShouldRun {
            idleActivitySimulator.start(idleDelay: idleActivityDelay)
        } else {
            idleActivitySimulator.stop()
        }
    }

    private static func clampedIdleActivityDelayMinutes(_ minutes: Int) -> Int {
        // Thresholds avoid subtracting Int.min/Int.max when repairing persisted values.
        if minutes <= 1 { return 1 }
        if minutes <= 3 { return 2 }
        return 5
    }

    private func installWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers = [
            center.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.pauseForScreenLockIfNeeded() }
            },
            center.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.resumeFromPolicyPause() }
            }
        ]
    }

    private func installPowerSourceObserver() {
        let context = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        guard let source = IOPSNotificationCreateRunLoopSource({ context in
            guard let context else { return }
            let controller = Unmanaged<KeepAwakeController>.fromOpaque(context).takeUnretainedValue()
            Task { @MainActor in controller.handlePowerSourceChange() }
        }, context)?.takeRetainedValue() else { return }
        powerSourceRunLoopSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
    }

    private func pauseForScreenLockIfNeeded() {
        guard pauseWhenScreenLocked, isActive else { return }
        isPaused = true
        pauseReason = Self.screenLockPauseReason
        releaseAssertions()
        applyIdleActivitySimulation()
    }

    private func resumeFromPolicyPause() {
        guard isActive, isPaused, pauseReason == Self.screenLockPauseReason else { return }
        isPaused = false
        pauseReason = nil
        refreshAssertions()
        applyIdleActivitySimulation()
    }

    private func handlePowerSourceChange() {
        guard deactivateOnBattery, isActive, currentPowerSourceIsBattery() else { return }
        deactivate()
    }

    private func scheduleExpirationTimer() {
        invalidateExpirationTimer()
        guard let activeUntil else { return }
        let sessionToken = expirationSessionToken
        let timer = Timer(timeInterval: max(0.1, activeUntil.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            Self.deliverMainRunLoopCallback { self?.expireSession(ifCurrent: sessionToken) }
        }
        RunLoop.main.add(timer, forMode: .common)
        expirationTimer = timer
    }

    private func invalidateExpirationTimer() {
        expirationSessionToken = UUID()
        expirationTimer?.invalidate()
        expirationTimer = nil
    }

    func expireSession(ifCurrent sessionToken: UUID) {
        guard sessionToken == expirationSessionToken else { return }
        deactivate()
    }

    nonisolated static func deliverMainRunLoopCallback(_ callback: @MainActor () -> Void) {
        precondition(Thread.isMainThread, "Keep Awake callbacks must run on the main run loop")
        MainActor.assumeIsolated(callback)
    }

    private func startTicker() {
        ticker?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.updateRemaining() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func updateRemaining() {
        guard isActive, let activeUntil else { remaining = nil; return }
        let nextRemaining = max(0, activeUntil.timeIntervalSinceNow)
        remaining = nextRemaining
        if nextRemaining <= 0 { deactivate() }
    }

    private func refreshAssertions() {
        guard isActive, !isPaused else { releaseAssertions(); return }
        guard holdAssertion(type: kIOPMAssertionTypeNoIdleSleep as CFString, storage: &idleAssertion) else {
            endSession()
            lastError = "Could not prevent system sleep."
            return
        }
        if allowDisplaySleep {
            releaseAssertion(&displayAssertion)
        } else if !holdAssertion(type: kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                 storage: &displayAssertion) {
            endSession()
            lastError = "Could not prevent display sleep."
        }
    }

    private func holdAssertion(type: CFString, storage: inout IOPMAssertionID) -> Bool {
        guard storage == 0 else { return true }
        var assertionID: IOPMAssertionID = 0
        let result = createPowerAssertion(type, IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                          "Geraldine Keep Awake" as CFString, &assertionID)
        guard result == kIOReturnSuccess else { return false }
        storage = assertionID
        return true
    }

    private func releaseAssertions() {
        releaseAssertion(&idleAssertion)
        releaseAssertion(&displayAssertion)
    }

    private func releaseAssertion(_ assertion: inout IOPMAssertionID) {
        guard assertion != 0 else { return }
        _ = releasePowerAssertion(assertion)
        assertion = 0
    }

    nonisolated static func isOnBatteryPower() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let source = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (source as String) == (kIOPSBatteryPowerValue as String)
    }

    private static let commands: Set<String> = ["activate", "deactivate", "toggle"]

    private static func command(from components: URLComponents) -> String? {
        let host = components.host?.lowercased()
        let path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        if host == "awake", !path.isEmpty { return path }
        if let host, commands.contains(host) { return host }
        return commands.contains(path) ? path : nil
    }

    private static func durationOverride(from components: URLComponents) -> (wasSpecified: Bool, seconds: TimeInterval?) {
        guard let items = components.queryItems else { return (false, nil) }
        if let raw = value(for: ["duration", "mode"], in: items)?.lowercased(),
           ["indefinite", "indefinitely", "forever"].contains(raw) {
            return (true, nil)
        }
        var total: TimeInterval = 0
        var specified = false
        if let hours = Double(value(for: ["hours", "hour"], in: items) ?? "") {
            total += max(0, hours) * 3600
            specified = true
        }
        if let minutes = Double(value(for: ["minutes", "minute", "mins", "min"], in: items) ?? "") {
            total += max(0, minutes) * 60
            specified = true
        }
        return specified ? (true, max(1, total)) : (false, nil)
    }

    private static func value(for names: Set<String>, in items: [URLQueryItem]) -> String? {
        items.first { names.contains($0.name.lowercased()) }?.value
    }

    static func durationString(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.up)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 { return minutes > 0 ? "\(hours)h \(minutes)m" : "\(hours)h" }
        if minutes > 0 { return secs > 0 && minutes < 10 ? "\(minutes)m \(secs)s" : "\(minutes)m" }
        return "\(secs)s"
    }
}
