import AppKit
import ApplicationServices
import CoreGraphics
import CryptoKit
import Darwin
import Foundation

enum DockActiveClickBehavior: String, CaseIterable, Identifiable {
    case system, hideApp, minimizeWindows, cycleWindows

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system:          return "System"
        case .hideApp:         return "Hide App"
        case .minimizeWindows: return "Minimize Windows"
        case .cycleWindows:    return "Cycle Windows"
        }
    }
}

enum DockActiveClickInterceptionPolicy {
    /// Custom active-app click actions only intercept when the frontmost target
    /// currently owns a visible window; deferred so inactive/System clicks skip AX.
    static func shouldIntercept(behavior: DockActiveClickBehavior, targetIsFrontmost: Bool,
                                hasVisibleWindow: () -> Bool) -> Bool {
        behavior != .system && targetIsFrontmost && hasVisibleWindow()
    }
}

/// Click intent decided from the event and preferences alone, before any AX query.
enum DockClickIntent: Equatable {
    case middleClick(DockMiddleClickBehavior)
    case shiftClickNewWindow
    case activeClick(DockActiveClickBehavior)

    static func intent(type: CGEventType, buttonNumber: Int64, flags: CGEventFlags,
                       middleClickBehavior: DockMiddleClickBehavior, shiftClickNewWindow: Bool,
                       activeClickBehavior: DockActiveClickBehavior) -> DockClickIntent? {
        switch type {
        case .otherMouseDown:
            return (buttonNumber == 2 && middleClickBehavior != .system) ? .middleClick(middleClickBehavior) : nil
        case .leftMouseDown:
            if flags.contains(.maskShift), shiftClickNewWindow { return .shiftClickNewWindow }
            return activeClickBehavior != .system ? .activeClick(activeClickBehavior) : nil
        default:
            return nil
        }
    }
}

/// Screen-edge strip that can hold a Dock item (Quartz coordinates, y downward).
/// Clicks outside this band never query the Dock.
struct DockEdgeBand: Equatable {
    enum Edge: String { case bottom, left, right }

    static let margin: CGFloat = 40
    static let defaultTileSize: CGFloat = 64
    static let defaultMagnifiedSize: CGFloat = 128

    let edge: Edge
    let depth: CGFloat

    init(edge: Edge, depth: CGFloat) {
        self.edge = edge
        self.depth = depth
    }

    init(orientation: String?, tileSize: Double?, magnifies: Bool, magnifiedSize: Double?) {
        let tile = Self.size(tileSize) ?? Self.defaultTileSize
        let magnified = magnifies ? (Self.size(magnifiedSize) ?? Self.defaultMagnifiedSize) : 0
        self.init(edge: orientation.flatMap(Edge.init(rawValue:)) ?? .bottom, depth: max(tile, magnified) + Self.margin)
    }

    init(dockPreferences defaults: UserDefaults?) {
        self.init(
            orientation: defaults?.string(forKey: "orientation"),
            tileSize: defaults?.object(forKey: "tilesize") as? Double,
            magnifies: defaults?.bool(forKey: "magnification") ?? false,
            magnifiedSize: defaults?.object(forKey: "largesize") as? Double
        )
    }

    func contains(_ point: CGPoint, displayBounds: CGRect) -> Bool {
        guard displayBounds.contains(point) else { return false }
        switch edge {
        case .bottom: return point.y >= displayBounds.maxY - depth
        case .left:   return point.x < displayBounds.minX + depth
        case .right:  return point.x >= displayBounds.maxX - depth
        }
    }

    static func displayBounds(containing point: CGPoint) -> CGRect? {
        var display: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(point, 1, &display, &count) == .success, count > 0 else { return nil }
        return CGDisplayBounds(display)
    }

    private static func size(_ value: Double?) -> CGFloat? {
        guard let value, value.isFinite, value > 0 else { return nil }
        return min(max(CGFloat(value), 16), 256)
    }
}

enum DockMiddleClickBehavior: String, CaseIterable, Identifiable {
    case system, hideApp, minimizeWindows, newWindow, quitApp

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system:          return "System"
        case .hideApp:         return "Hide App"
        case .minimizeWindows: return "Minimize Windows"
        case .newWindow:       return "New Window"
        case .quitApp:         return "Quit App"
        }
    }
}

enum PowerToolResultStatus: Equatable, Sendable { case success, warning, failure }

struct PowerToolResult: Equatable, Sendable {
    let message: String
    let status: PowerToolResultStatus

    static func success(_ message: String) -> Self { Self(message: message, status: .success) }
    static func warning(_ message: String) -> Self { Self(message: message, status: .warning) }
    static func failure(_ message: String) -> Self { Self(message: message, status: .failure) }
}

enum PowerToolAction {
    case hideAllWindows, isolateFrontWindow, minimizeAllWindows
    case newFinderTextFile(markdown: Bool)
    case copyFinderPaths, copyFinderSHA256, openFinderTerminal
    case copyFinderSelectionToFolder, moveFinderSelectionToFolder
    case clearClipboard, sleepDisplays, ejectDisks, emptyTrash
}

struct PowerToolsOperationCoordinator {
    struct Ownership: Equatable, Sendable {
        let identifier: UUID
        let actionID: String
    }

    private(set) var ownership: Ownership?
    private(set) var latestResult: PowerToolResult?
    private(set) var latestResultOwnership: Ownership?

    var runningActionID: String? { ownership?.actionID }

    mutating func begin(actionID: String, identifier: UUID = UUID()) -> Ownership? {
        guard ownership == nil else { return nil }
        let newOwnership = Ownership(identifier: identifier, actionID: actionID)
        ownership = newOwnership
        latestResult = nil
        latestResultOwnership = nil
        return newOwnership
    }

    @discardableResult
    mutating func finish(_ finishingOwnership: Ownership, result: PowerToolResult) -> Bool {
        guard ownership == finishingOwnership else { return false }
        ownership = nil
        latestResult = result
        latestResultOwnership = finishingOwnership
        return true
    }

    mutating func invalidate() { ownership = nil }

    mutating func clearResult() {
        latestResult = nil
        latestResultOwnership = nil
    }

    func isLatestResult(ownedBy completedOwnership: Ownership) -> Bool {
        latestResultOwnership == completedOwnership
    }
}

enum PowerToolsEffectRunner {
    static func run<Output: Sendable>(_ effect: @escaping @Sendable () -> Output) async -> Output {
        await Task.detached(priority: .userInitiated) { effect() }.value
    }
}

private enum PowerToolKeys {
    static let dockActionsEnabled = "powerTools.dock.actionsEnabled"
    static let dockWindowPreviewsEnabled = "powerTools.dock.windowPreviewsEnabled"
    static let activeDockClickBehavior = "powerTools.dock.activeClickBehavior"
    static let middleClickBehavior = "powerTools.dock.middleClickBehavior"
    static let shiftClickNewWindow = "powerTools.dock.shiftClickNewWindow"
    static let unminimizeOnActivation = "powerTools.window.unminimizeOnActivation"
    static let greenButtonFillsWindow = "powerTools.window.greenButtonFillsWindow"
    static let yellowButtonHidesApp = "powerTools.window.yellowButtonHidesApp"
    static let missionControlTwoFingerClose = "powerTools.window.missionControlTwoFingerClose"
    static let commandQDoubleTap = "powerTools.keyboard.commandQDoubleTap"
    static let commandWDoubleTap = "powerTools.keyboard.commandWDoubleTap"
    static let finderReturnOpens = "powerTools.finder.returnOpens"
    static let finderCutPaste = "powerTools.finder.cutPaste"
    static let finderOptionNNewFile = "powerTools.finder.optionNNewFile"
    static let finderBackspaceMovesToTrash = "powerTools.finder.backspaceMovesToTrash"
}

@MainActor
final class PowerToolsController: ObservableObject {
    @Published private(set) var accessibilityTrusted = Permissions.hasAccessibilityAccess()
    @Published private(set) var screenRecordingTrusted = Permissions.hasScreenRecordingAccess()
    @Published private(set) var runningActionID: String?
    @Published private(set) var lastResult: PowerToolResult?

    @Published var dockWindowPreviewsEnabled: Bool { didSet { persist(dockWindowPreviewsEnabled, PowerToolKeys.dockWindowPreviewsEnabled) } }
    @Published var dockActionsEnabled: Bool { didSet { persist(dockActionsEnabled, PowerToolKeys.dockActionsEnabled) } }
    @Published var activeDockClickBehavior: DockActiveClickBehavior { didSet { persist(activeDockClickBehavior.rawValue, PowerToolKeys.activeDockClickBehavior) } }
    @Published var middleClickBehavior: DockMiddleClickBehavior { didSet { persist(middleClickBehavior.rawValue, PowerToolKeys.middleClickBehavior) } }
    @Published var shiftClickNewWindow: Bool { didSet { persist(shiftClickNewWindow, PowerToolKeys.shiftClickNewWindow) } }
    @Published var unminimizeOnActivation: Bool { didSet { persist(unminimizeOnActivation, PowerToolKeys.unminimizeOnActivation) } }
    @Published var greenButtonFillsWindow: Bool { didSet { persist(greenButtonFillsWindow, PowerToolKeys.greenButtonFillsWindow) } }
    @Published var yellowButtonHidesApp: Bool { didSet { persist(yellowButtonHidesApp, PowerToolKeys.yellowButtonHidesApp) } }
    @Published var missionControlTwoFingerClose: Bool { didSet { persist(missionControlTwoFingerClose, PowerToolKeys.missionControlTwoFingerClose) } }
    @Published var commandQDoubleTap: Bool { didSet { persist(commandQDoubleTap, PowerToolKeys.commandQDoubleTap) } }
    @Published var commandWDoubleTap: Bool { didSet { persist(commandWDoubleTap, PowerToolKeys.commandWDoubleTap) } }
    @Published var finderReturnOpens: Bool { didSet { persist(finderReturnOpens, PowerToolKeys.finderReturnOpens) } }
    @Published var finderCutPaste: Bool { didSet { persist(finderCutPaste, PowerToolKeys.finderCutPaste) } }
    @Published var finderOptionNNewFile: Bool { didSet { persist(finderOptionNNewFile, PowerToolKeys.finderOptionNNewFile) } }
    @Published var finderBackspaceMovesToTrash: Bool { didSet { persist(finderBackspaceMovesToTrash, PowerToolKeys.finderBackspaceMovesToTrash) } }

    let finder = FinderPowerToolsService()
    let system = SystemPowerToolsService()

    private let defaults: UserDefaults
    private let dockService = DockInteractionService()
    private let dockPreviewService = DockWindowPreviewService()
    private let trafficLightService = TrafficLightButtonService()
    private let missionControlCloseService = MissionControlCloseService()
    private let keyboardService = KeyboardPowerToolsService()
    private let windowService = WindowActionService()
    private var operationCoordinator = PowerToolsOperationCoordinator()

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        dockWindowPreviewsEnabled = defaults.bool(forKey: PowerToolKeys.dockWindowPreviewsEnabled)
        dockActionsEnabled = defaults.bool(forKey: PowerToolKeys.dockActionsEnabled)
        activeDockClickBehavior = defaults.string(forKey: PowerToolKeys.activeDockClickBehavior)
            .flatMap(DockActiveClickBehavior.init(rawValue:)) ?? .system
        middleClickBehavior = defaults.string(forKey: PowerToolKeys.middleClickBehavior)
            .flatMap(DockMiddleClickBehavior.init(rawValue:)) ?? .system
        shiftClickNewWindow = defaults.bool(forKey: PowerToolKeys.shiftClickNewWindow)
        unminimizeOnActivation = defaults.bool(forKey: PowerToolKeys.unminimizeOnActivation)
        greenButtonFillsWindow = defaults.bool(forKey: PowerToolKeys.greenButtonFillsWindow)
        yellowButtonHidesApp = defaults.bool(forKey: PowerToolKeys.yellowButtonHidesApp)
        missionControlTwoFingerClose = defaults.object(forKey: PowerToolKeys.missionControlTwoFingerClose) as? Bool ?? true
        commandQDoubleTap = defaults.bool(forKey: PowerToolKeys.commandQDoubleTap)
        commandWDoubleTap = defaults.bool(forKey: PowerToolKeys.commandWDoubleTap)
        finderReturnOpens = defaults.bool(forKey: PowerToolKeys.finderReturnOpens)
        finderCutPaste = defaults.bool(forKey: PowerToolKeys.finderCutPaste)
        finderOptionNNewFile = defaults.bool(forKey: PowerToolKeys.finderOptionNNewFile)
        finderBackspaceMovesToTrash = defaults.bool(forKey: PowerToolKeys.finderBackspaceMovesToTrash)
    }

    private func persist(_ value: Any, _ key: String) {
        defaults.set(value, forKey: key)
        applyHooks()
    }

    func start() {
        refreshAccessibility()
        applyHooks()
    }

    func stop() {
        dockService.stop()
        dockPreviewService.stop()
        trafficLightService.stop()
        missionControlCloseService.stop()
        keyboardService.stop()
        windowService.stopActivationObserver()
    }

    func refreshAccessibility(prompt: Bool = false) {
        accessibilityTrusted = prompt ? Permissions.requestAccessibilityAccess() : Permissions.hasAccessibilityAccess()
        screenRecordingTrusted = Permissions.hasScreenRecordingAccess()
        dockPreviewService.updateScreenRecordingAccess(screenRecordingTrusted)
        applyHooks()
    }

    func requestDockPreviewThumbnails() {
        screenRecordingTrusted = Permissions.requestScreenRecordingAccess()
        dockPreviewService.updateScreenRecordingAccess(screenRecordingTrusted)
        if !screenRecordingTrusted { Permissions.openScreenRecordingSettings() }
    }

    func beginAction(actionID: String) -> PowerToolsOperationCoordinator.Ownership? {
        guard let ownership = operationCoordinator.begin(actionID: actionID) else { return nil }
        publishOperationState()
        return ownership
    }

    @discardableResult
    func perform(ownership: PowerToolsOperationCoordinator.Ownership, action: PowerToolAction) async -> Bool {
        let result = await result(for: action)
        guard operationCoordinator.finish(ownership, result: result) else { return false }
        publishOperationState()
        return true
    }

    func clearResult() {
        operationCoordinator.clearResult()
        publishOperationState()
    }

    func isLatestResult(ownedBy ownership: PowerToolsOperationCoordinator.Ownership) -> Bool {
        operationCoordinator.isLatestResult(ownedBy: ownership)
    }

    private func result(for action: PowerToolAction) async -> PowerToolResult {
        switch action {
        case .hideAllWindows:
            WindowActionService.hideAllWindows()
            return .success("Hid visible app windows.")
        case .isolateFrontWindow:
            return WindowActionService.isolateFrontWindow()
        case .minimizeAllWindows:
            WindowActionService.minimizeWindows()
            return .success("Minimized visible windows.")
        case .newFinderTextFile(let markdown): return await finder.createTextFile(markdown: markdown)
        case .copyFinderPaths:                 return finder.copySelectedPaths()
        case .copyFinderSHA256:                return await finder.copyChecksumSHA256()
        case .openFinderTerminal:              return await finder.openTerminalHere()
        case .copyFinderSelectionToFolder:     return await finder.chooseDestinationAndTransfer(copy: true)
        case .moveFinderSelectionToFolder:     return await finder.chooseDestinationAndTransfer(copy: false)
        case .clearClipboard:                  return system.clearClipboard()
        case .sleepDisplays:                   return await system.sleepDisplays()
        case .ejectDisks:                      return await system.ejectAllDisks()
        case .emptyTrash:                      return await system.emptyTrash()
        }
    }

    private func publishOperationState() {
        runningActionID = operationCoordinator.runningActionID
        lastResult = operationCoordinator.latestResult
    }

    private func applyHooks() {
        guard accessibilityTrusted else { stop(); return }
        let needsDockTap = dockActionsEnabled &&
            (activeDockClickBehavior != .system || middleClickBehavior != .system || shiftClickNewWindow)
        needsDockTap ? dockService.start() : dockService.stop()
        dockWindowPreviewsEnabled ? dockPreviewService.start() : dockPreviewService.stop()
        (greenButtonFillsWindow || yellowButtonHidesApp) ? trafficLightService.start() : trafficLightService.stop()
        missionControlTwoFingerClose ? missionControlCloseService.start() : missionControlCloseService.stop()
        let needsKeyboardTap = commandQDoubleTap || commandWDoubleTap || finderReturnOpens ||
            finderCutPaste || finderOptionNNewFile || finderBackspaceMovesToTrash
        needsKeyboardTap ? keyboardService.start() : keyboardService.stop()
        unminimizeOnActivation ? windowService.startActivationObserver() : windowService.stopActivationObserver()
    }
}

struct MissionControlTransformMath {
    static func contains(screenPoint: CGPoint, windowSize: CGSize, screenToWindow: CGAffineTransform) -> Bool {
        guard windowSize.width > 0, windowSize.height > 0 else { return false }
        return CGRect(origin: .zero, size: windowSize).insetBy(dx: -2, dy: -2)
            .contains(screenPoint.applying(screenToWindow))
    }
}

struct MissionControlWindowCandidate {
    let processIdentifier: pid_t
    let windowID: CGWindowID
    let windowSize: CGSize
    let screenToWindow: CGAffineTransform
}

enum MissionControlWindowTargeting {
    /// Returns the sole hit in WindowServer front-to-back order; nil if ambiguous.
    static func candidate(at screenPoint: CGPoint,
                          in candidates: [MissionControlWindowCandidate]) -> MissionControlWindowCandidate? {
        var match: MissionControlWindowCandidate?
        for candidate in candidates where MissionControlTransformMath.contains(
            screenPoint: screenPoint, windowSize: candidate.windowSize, screenToWindow: candidate.screenToWindow
        ) {
            guard match == nil else { return nil }
            match = candidate
        }
        return match
    }
}

private typealias SLSMainConnectionIDFunction = @convention(c) () -> Int32
private typealias SLSGetWindowTransformFunction = @convention(c) (Int32, CGWindowID, UnsafeMutablePointer<CGAffineTransform>) -> CGError
private typealias AXUIElementGetWindowFunction = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

private enum MissionControlWindowServer {
    private static let skyLightHandle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    private static let mainConnectionID: SLSMainConnectionIDFunction? = symbol("SLSMainConnectionID")
    private static let getWindowTransform: SLSGetWindowTransformFunction? =
        symbol("SLSGetWindowTransform") ?? symbol("CGSGetWindowTransform")

    static func window(at screenPoint: CGPoint, messagingTimeout: Float? = nil) -> AXUIElement? {
        guard let mainConnectionID, let getWindowTransform, AXTools.supportsWindowID else { return nil }
        let connection = mainConnectionID()
        var candidates: [MissionControlWindowCandidate] = []
        for info in WindowServerHitTest.onScreenWindows() {
            guard let windowID = info[kCGWindowNumber as String] as? CGWindowID,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t, pid != 0,
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 0, bounds.height > 0 else { continue }
            var screenToWindow = CGAffineTransform.identity
            guard getWindowTransform(connection, windowID, &screenToWindow) == .success,
                  MissionControlTransformMath.contains(screenPoint: screenPoint, windowSize: bounds.size,
                                                       screenToWindow: screenToWindow) else { continue }
            candidates.append(MissionControlWindowCandidate(
                processIdentifier: pid, windowID: windowID, windowSize: bounds.size, screenToWindow: screenToWindow
            ))
        }
        guard let candidate = MissionControlWindowTargeting.candidate(at: screenPoint, in: candidates),
              let app = NSRunningApplication(processIdentifier: candidate.processIdentifier) else { return nil }
        return AXTools.windows(of: app, messagingTimeout: messagingTimeout).first {
            AXTools.windowID(of: $0) == candidate.windowID
        }
    }

    private static func symbol<T>(_ name: String) -> T? {
        guard let skyLightHandle, let raw = dlsym(skyLightHandle, name) else { return nil }
        return unsafeBitCast(raw, to: T.self)
    }
}

final class MissionControlCloseService {
    private lazy var tap = EventTapService(mask: CGEventMask(1 << CGEventType.rightMouseDown.rawValue)) { [weak self] _, event in
        self?.handle(event: event) ?? false
    }

    func start() { tap.start() }
    func stop() { tap.stop() }

    private func handle(event: CGEvent) -> Bool {
        let timeout = AXTools.eventTapMessagingTimeout
        guard UserDefaults.standard.object(forKey: PowerToolKeys.missionControlTwoFingerClose) as? Bool ?? true,
              AXTools.missionControlGroup(messagingTimeout: timeout) != nil,
              let window = MissionControlWindowServer.window(at: event.location, messagingTimeout: timeout) else {
            return false
        }
        AXTools.unbounded(window)
        DispatchQueue.main.async { AXTools.close(window: window) }
        return true
    }
}

/// Shared CGEvent-tap wrapper. Filtering taps deliver on `EventTapThread` (never the
/// main run loop) so a busy UI cannot stall global input; listen-only taps stay on main.
/// Handlers run off the main thread, bound AX calls with `AXTools.eventTapMessagingTimeout`,
/// pass through on timeout, and dispatch resulting work asynchronously to the main queue.
final class EventTapService {
    private let mask: CGEventMask
    private let options: CGEventTapOptions
    private let handler: (CGEventType, CGEvent) -> Bool
    private let lock = NSLock()
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    init(mask: CGEventMask, options: CGEventTapOptions = .defaultTap,
         handler: @escaping (CGEventType, CGEvent) -> Bool) {
        self.mask = mask
        self.options = options
        self.handler = handler
    }

    deinit { stop() }

    static func deliversOnMainRunLoop(_ options: CGEventTapOptions) -> Bool { options == .listenOnly }

    private var deliveryRunLoop: CFRunLoop {
        Self.deliversOnMainRunLoop(options) ? CFRunLoopGetMain() : EventTapThread.shared.runLoop
    }

    @discardableResult
    func start() -> Bool {
        lock.withLock {
            guard eventTap == nil else { return true }
            guard let tap = CGEvent.tapCreate(
                tap: .cgSessionEventTap, place: .headInsertEventTap, options: options,
                eventsOfInterest: mask, callback: Self.callback,
                userInfo: Unmanaged.passUnretained(self).toOpaque()
            ) else { return false }
            guard let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0) else {
                CFMachPortInvalidate(tap)
                return false
            }
            eventTap = tap
            runLoopSource = source
            let runLoop = deliveryRunLoop
            CFRunLoopAddSource(runLoop, source, .commonModes)
            CFRunLoopWakeUp(runLoop)
            CGEvent.tapEnable(tap: tap, enable: true)
            return true
        }
    }

    /// Returns only once no callback is running or can still arrive.
    func stop() {
        let (tap, source) = lock.withLock { () -> (CFMachPort?, CFRunLoopSource?) in
            defer { eventTap = nil; runLoopSource = nil }
            return (eventTap, runLoopSource)
        }
        guard let tap else { return }
        let runLoop = deliveryRunLoop
        let teardown = {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source { CFRunLoopRemoveSource(runLoop, source, .commonModes) }
            CFMachPortInvalidate(tap)
        }
        if Self.deliversOnMainRunLoop(options) { teardown() } else { EventTapThread.shared.sync(teardown) }
    }

    private func reenable() {
        lock.withLock {
            if let eventTap { CGEvent.tapEnable(tap: eventTap, enable: true) }
        }
    }

    private static let callback: CGEventTapCallBack = { _, type, event, refcon in
        guard let refcon else { return Unmanaged.passUnretained(event) }
        let service = Unmanaged<EventTapService>.fromOpaque(refcon).takeUnretainedValue()
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            service.reenable()
            return Unmanaged.passUnretained(event)
        }
        return service.handler(type, event) ? nil : Unmanaged.passUnretained(event)
    }
}

/// Dedicated user-interactive run loop for filtering event taps.
final class EventTapThread: Thread {
    static let shared: EventTapThread = {
        let thread = EventTapThread()
        thread.name = "com.vincent.geraldine.event-taps"
        thread.qualityOfService = .userInteractive
        thread.start()
        thread.started.wait()
        return thread
    }()

    private let started = DispatchSemaphore(value: 0)
    private var startedRunLoop: CFRunLoop?
    var runLoop: CFRunLoop { startedRunLoop! }

    override func main() {
        startedRunLoop = CFRunLoopGetCurrent()
        RunLoop.current.add(NSMachPort(), forMode: .default)
        started.signal()
        while true { _ = RunLoop.current.run(mode: .default, before: .distantFuture) }
    }

    func sync(_ body: @escaping () -> Void) {
        if Thread.current === self { body(); return }
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue) {
            body()
            done.signal()
        }
        CFRunLoopWakeUp(runLoop)
        done.wait()
    }
}

final class DockInteractionService {
    private static let dockPreferences = UserDefaults(suiteName: "com.apple.dock")

    private lazy var tap = EventTapService(
        mask: CGEventMask(1 << CGEventType.leftMouseDown.rawValue) |
            CGEventMask(1 << CGEventType.otherMouseDown.rawValue)
    ) { [weak self] type, event in
        self?.handle(type: type, event: event) ?? false
    }

    func start() { tap.start() }
    func stop() { tap.stop() }

    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        let defaults = UserDefaults.standard
        guard defaults.bool(forKey: PowerToolKeys.dockActionsEnabled),
              let intent = DockClickIntent.intent(
                  type: type,
                  buttonNumber: event.getIntegerValueField(.mouseEventButtonNumber),
                  flags: event.flags,
                  middleClickBehavior: defaults.string(forKey: PowerToolKeys.middleClickBehavior)
                      .flatMap(DockMiddleClickBehavior.init(rawValue:)) ?? .system,
                  shiftClickNewWindow: defaults.bool(forKey: PowerToolKeys.shiftClickNewWindow),
                  activeClickBehavior: defaults.string(forKey: PowerToolKeys.activeDockClickBehavior)
                      .flatMap(DockActiveClickBehavior.init(rawValue:)) ?? .system
              ) else { return false }

        let point = event.location
        guard let displayBounds = DockEdgeBand.displayBounds(containing: point),
              DockEdgeBand(dockPreferences: Self.dockPreferences).contains(point, displayBounds: displayBounds),
              let dockPID = DockWindowPreviewAccessibility.dockProcessIdentifier(),
              let target = DockWindowPreviewAccessibility.target(
                  at: point, dockProcessIdentifier: dockPID,
                  candidates: DockWindowPreviewAccessibility.applicationCandidates(),
                  messagingTimeout: AXTools.eventTapMessagingTimeout
              ) else { return false }

        switch intent {
        case .middleClick(let behavior):
            DispatchQueue.main.async { Self.performMiddleClick(behavior, app: target.app) }
            return true
        case .shiftClickNewWindow:
            DispatchQueue.main.async { WindowActionService.openNewWindow(for: target.app) }
            return true
        case .activeClick(let behavior):
            let timeout = AXTools.eventTapMessagingTimeout
            let targetIsFrontmost =
                target.app.processIdentifier == NSWorkspace.shared.frontmostApplication?.processIdentifier &&
                AXTools.reportsFrontmost(target.app, messagingTimeout: timeout)
            guard DockActiveClickInterceptionPolicy.shouldIntercept(
                behavior: behavior, targetIsFrontmost: targetIsFrontmost,
                hasVisibleWindow: { WindowActionService.hasVisibleWindow(of: target.app, messagingTimeout: timeout) }
            ) else { return false }
            DispatchQueue.main.async { Self.performActiveClick(behavior, app: target.app) }
            return true
        }
    }

    private static func performActiveClick(_ behavior: DockActiveClickBehavior, app: NSRunningApplication) {
        switch behavior {
        case .system:          break
        case .hideApp:         app.hide()
        case .minimizeWindows: WindowActionService.minimizeWindows(of: app)
        case .cycleWindows:    WindowActionService.cycleWindows(of: app)
        }
    }

    private static func performMiddleClick(_ behavior: DockMiddleClickBehavior, app: NSRunningApplication) {
        switch behavior {
        case .system:          break
        case .hideApp:         app.hide()
        case .minimizeWindows: WindowActionService.minimizeWindows(of: app)
        case .newWindow:       WindowActionService.openNewWindow(for: app)
        case .quitApp:         app.terminate()
        }
    }
}

/// WindowServer's on-screen window list (answers without messaging owning apps).
enum WindowServerHitTest {
    struct Window: Equatable {
        let processIdentifier: pid_t
        let bounds: CGRect
    }

    static func onScreenWindows() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
    }

    static func frontmostWindow(at point: CGPoint) -> Window? {
        frontmostWindow(at: point, in: onScreenWindows())
    }

    /// Front-most layer-0 window under `point`; nil if covered by a menu/panel/overlay.
    static func frontmostWindow(at point: CGPoint, in windowInfo: [[String: Any]]) -> Window? {
        for info in windowInfo {
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.contains(point) else { continue }
            if let alpha = info[kCGWindowAlpha as String] as? Double, alpha <= 0 { continue }
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? pid_t else { return nil }
            return Window(processIdentifier: pid, bounds: bounds)
        }
        return nil
    }
}

enum TrafficLightRegion {
    static let height: CGFloat = 60
    static let width: CGFloat = 120

    static func contains(_ point: CGPoint, windowBounds: CGRect) -> Bool {
        guard windowBounds.contains(point), point.y - windowBounds.minY < height else { return false }
        return point.x - windowBounds.minX < width || windowBounds.maxX - point.x <= width
    }
}

final class TrafficLightButtonService {
    private lazy var tap = EventTapService(mask: CGEventMask(1 << CGEventType.leftMouseDown.rawValue)) { [weak self] _, event in
        self?.handle(event: event) ?? false
    }

    func start() { tap.start() }
    func stop() { tap.stop() }

    private func handle(event: CGEvent) -> Bool {
        let point = event.location
        let timeout = AXTools.eventTapMessagingTimeout
        guard !event.flags.contains(.maskAlternate),
              let frontWindow = WindowServerHitTest.frontmostWindow(at: point),
              TrafficLightRegion.contains(point, windowBounds: frontWindow.bounds),
              let element = AXTools.element(at: point, inApplication: frontWindow.processIdentifier, messagingTimeout: timeout),
              let subrole = AXTools.string(element, kAXSubroleAttribute) else { return false }

        let defaults = UserDefaults.standard
        if subrole == "AXZoomButton", defaults.bool(forKey: PowerToolKeys.greenButtonFillsWindow),
           let window = AXTools.window(containing: element, messagingTimeout: timeout) {
            AXTools.unbounded(window)
            DispatchQueue.main.async { WindowActionService.fillOrRestore(window: window) }
            return true
        }
        if subrole == "AXMinimizeButton", defaults.bool(forKey: PowerToolKeys.yellowButtonHidesApp),
           let app = AXTools.runningApplication(for: element) {
            DispatchQueue.main.async { app.hide() }
            return true
        }
        return false
    }
}

// MARK: - Keyboard Power Tools Reducer

enum KeyboardPowerToolsKeyCode {
    static let q: Int64 = 12
    static let w: Int64 = 13
    static let x: Int64 = 7
    static let v: Int64 = 9
    static let n: Int64 = 45
    static let returnKey: Int64 = 36
    static let delete: Int64 = 51

    /// Fast-path gate evaluated before any `UserDefaults`, `NSWorkspace`, or lock access.
    static func mayHandle(keyCode: Int64, modifiers: KeyboardPowerToolsModifiers) -> Bool {
        switch keyCode {
        case q, w, x, v:        return modifiers == .command
        case n:                 return modifiers == .option
        case returnKey, delete: return modifiers.isEmpty
        default:                return false
        }
    }
}

struct KeyboardPowerToolsModifiers: OptionSet, Equatable, Sendable {
    let rawValue: UInt8
    static let command = Self(rawValue: 1 << 0)
    static let shift   = Self(rawValue: 1 << 1)
    static let control = Self(rawValue: 1 << 2)
    static let option  = Self(rawValue: 1 << 3)

    static func normalized(from flags: CGEventFlags) -> Self {
        var modifiers: Self = []
        if flags.contains(.maskCommand) { modifiers.insert(.command) }
        if flags.contains(.maskShift) { modifiers.insert(.shift) }
        if flags.contains(.maskControl) { modifiers.insert(.control) }
        if flags.contains(.maskAlternate) { modifiers.insert(.option) }
        return modifiers
    }
}

struct KeyboardPowerToolsPreferences: Equatable, Sendable {
    let commandQDoubleTap: Bool
    let commandWDoubleTap: Bool
    let finderReturnOpens: Bool
    let finderCutPaste: Bool
    let finderOptionNNewFile: Bool
    let finderBackspaceMovesToTrash: Bool
}

struct KeyboardPowerToolsInput: Equatable, Sendable {
    let keyCode: Int64
    let modifiers: KeyboardPowerToolsModifiers
    let isAutorepeat: Bool
    let timestamp: TimeInterval
    let frontmostProcessIdentifier: pid_t?
    let frontmostBundleIdentifier: String?
    let finderCanHandleFileShortcut: Bool
    let hasFinderCutSession: Bool
}

enum KeyboardPowerToolsEffect: Equatable, Sendable {
    case beep, openFinderSelection, createTextFile, moveFinderSelectionToTrash, prepareCut, pasteCut
}

enum KeyboardPowerToolsFileEffect: Equatable, Sendable {
    case createTextFile, moveFinderSelectionToTrash, prepareCut, pasteCut
}

struct KeyboardPowerToolsFileEffectCoordinator {
    struct Ownership: Equatable, Sendable {
        let identifier: UUID
        let effect: KeyboardPowerToolsFileEffect
    }

    private(set) var ownership: Ownership?
    private var queuedOwnerships: [Ownership] = []
    var queuedEffects: [KeyboardPowerToolsFileEffect] { queuedOwnerships.map(\.effect) }

    mutating func enqueue(_ effect: KeyboardPowerToolsFileEffect, identifier: UUID = UUID()) -> Ownership {
        let item = Ownership(identifier: identifier, effect: effect)
        if ownership == nil { ownership = item } else { queuedOwnerships.append(item) }
        return item
    }

    func isActive(_ candidate: Ownership) -> Bool { ownership == candidate }

    mutating func complete(_ completedOwnership: Ownership) -> Ownership? {
        guard ownership == completedOwnership else { return nil }
        ownership = queuedOwnerships.isEmpty ? nil : queuedOwnerships.removeFirst()
        return ownership
    }

    mutating func invalidate() {
        ownership = nil
        queuedOwnerships.removeAll()
    }
}

struct KeyboardPowerToolsDecision: Equatable, Sendable {
    let suppress: Bool
    let effect: KeyboardPowerToolsEffect?

    static let pass = Self(suppress: false, effect: nil)
    static func suppressing(_ effect: KeyboardPowerToolsEffect? = nil) -> Self { Self(suppress: true, effect: effect) }
}

struct KeyboardPowerToolsReducer {
    private struct SafetyPressKey: Hashable {
        let processIdentifier: pid_t
        let keyCode: Int64
    }

    private var pendingSafetyPresses: [SafetyPressKey: TimeInterval] = [:]
    var pendingSafetyPressCount: Int { pendingSafetyPresses.count }

    mutating func reduce(input: KeyboardPowerToolsInput,
                         preferences: KeyboardPowerToolsPreferences) -> KeyboardPowerToolsDecision {
        if input.modifiers == .command {
            if (input.keyCode == KeyboardPowerToolsKeyCode.q && preferences.commandQDoubleTap) ||
               (input.keyCode == KeyboardPowerToolsKeyCode.w && preferences.commandWDoubleTap) {
                return safetyDecision(for: input)
            }
        }
        guard input.frontmostBundleIdentifier == "com.apple.finder",
              input.finderCanHandleFileShortcut,
              let effect = Self.finderEffect(keyCode: input.keyCode, modifiers: input.modifiers,
                                             preferences: preferences, hasFinderCutSession: input.hasFinderCutSession) else {
            return .pass
        }
        return .suppressing(input.isAutorepeat ? nil : effect)
    }

    static func finderEffect(keyCode: Int64, modifiers: KeyboardPowerToolsModifiers,
                             preferences: KeyboardPowerToolsPreferences,
                             hasFinderCutSession: Bool) -> KeyboardPowerToolsEffect? {
        if keyCode == KeyboardPowerToolsKeyCode.returnKey, modifiers.isEmpty, preferences.finderReturnOpens {
            return .openFinderSelection
        }
        if keyCode == KeyboardPowerToolsKeyCode.n, modifiers == .option, preferences.finderOptionNNewFile {
            return .createTextFile
        }
        if keyCode == KeyboardPowerToolsKeyCode.delete, modifiers.isEmpty, preferences.finderBackspaceMovesToTrash {
            return .moveFinderSelectionToTrash
        }
        if modifiers == .command, preferences.finderCutPaste {
            if keyCode == KeyboardPowerToolsKeyCode.x { return .prepareCut }
            if keyCode == KeyboardPowerToolsKeyCode.v, hasFinderCutSession { return .pasteCut }
        }
        return nil
    }

    mutating func reset() { pendingSafetyPresses.removeAll() }

    private mutating func safetyDecision(for input: KeyboardPowerToolsInput) -> KeyboardPowerToolsDecision {
        guard !input.isAutorepeat else { return .suppressing() }
        let key = SafetyPressKey(processIdentifier: input.frontmostProcessIdentifier ?? 0, keyCode: input.keyCode)
        pendingSafetyPresses = pendingSafetyPresses.filter { input.timestamp - $0.value < 2 }
        let previous = pendingSafetyPresses[key]
        pendingSafetyPresses[key] = input.timestamp
        if let previous, input.timestamp - previous < 1.15 {
            pendingSafetyPresses[key] = nil
            return .pass
        }
        return .suppressing(.beep)
    }
}

// MARK: - Keyboard Power Tools Service

final class KeyboardPowerToolsService {
    @MainActor private static var fileEffectCoordinator = KeyboardPowerToolsFileEffectCoordinator()
    private var reducer = KeyboardPowerToolsReducer()

    private lazy var tap = EventTapService(mask: CGEventMask(1 << CGEventType.keyDown.rawValue)) { [weak self] _, event in
        self?.handle(event: event) ?? false
    }

    func start() { tap.start() }

    func stop() {
        tap.stop()
        reducer.reset()
    }

    /// Sees every keyDown system-wide; non-matching keycodes/modifiers exit
    /// immediately before touching `UserDefaults`, `NSWorkspace`, or locks.
    private func handle(event: CGEvent) -> Bool {
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let modifiers = KeyboardPowerToolsModifiers.normalized(from: event.flags)
        guard KeyboardPowerToolsKeyCode.mayHandle(keyCode: keyCode, modifiers: modifiers) else {
            return false
        }
        let defaults = UserDefaults.standard
        let preferences = KeyboardPowerToolsPreferences(
            commandQDoubleTap: defaults.bool(forKey: PowerToolKeys.commandQDoubleTap),
            commandWDoubleTap: defaults.bool(forKey: PowerToolKeys.commandWDoubleTap),
            finderReturnOpens: defaults.bool(forKey: PowerToolKeys.finderReturnOpens),
            finderCutPaste: defaults.bool(forKey: PowerToolKeys.finderCutPaste),
            finderOptionNNewFile: defaults.bool(forKey: PowerToolKeys.finderOptionNNewFile),
            finderBackspaceMovesToTrash: defaults.bool(forKey: PowerToolKeys.finderBackspaceMovesToTrash)
        )
        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let hasFinderCutSession = FinderPowerToolsService.shared.hasCutSession
        let finderCanHandle: Bool
        if let frontmostApp, frontmostApp.bundleIdentifier == "com.apple.finder",
           KeyboardPowerToolsReducer.finderEffect(keyCode: keyCode, modifiers: modifiers,
                                                  preferences: preferences,
                                                  hasFinderCutSession: hasFinderCutSession) != nil {
            finderCanHandle = AXTools.canHandleFinderFileShortcut(in: frontmostApp,
                                                                  messagingTimeout: AXTools.eventTapMessagingTimeout)
        } else {
            finderCanHandle = false
        }
        let input = KeyboardPowerToolsInput(
            keyCode: keyCode, modifiers: modifiers,
            isAutorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0,
            timestamp: ProcessInfo.processInfo.systemUptime,
            frontmostProcessIdentifier: frontmostApp?.processIdentifier,
            frontmostBundleIdentifier: frontmostApp?.bundleIdentifier,
            finderCanHandleFileShortcut: finderCanHandle,
            hasFinderCutSession: hasFinderCutSession
        )
        let decision = reducer.reduce(input: input, preferences: preferences)
        if let effect = decision.effect { dispatch(effect) }
        return decision.suppress
    }

    static func isFinderTrashShortcut(keyCode: Int64, flags: CGEventFlags) -> Bool {
        keyCode == KeyboardPowerToolsKeyCode.delete && KeyboardPowerToolsModifiers.normalized(from: flags).isEmpty
    }

    private func dispatch(_ effect: KeyboardPowerToolsEffect) {
        switch effect {
        case .beep:                       Task { @MainActor in NSSound.beep() }
        case .openFinderSelection:        Task { @MainActor in _ = FinderPowerToolsService.openFinderSelection() }
        case .createTextFile:             dispatchFile(.createTextFile)
        case .moveFinderSelectionToTrash: dispatchFile(.moveFinderSelectionToTrash)
        case .prepareCut:                 dispatchFile(.prepareCut)
        case .pasteCut:                   dispatchFile(.pasteCut)
        }
    }

    private func dispatchFile(_ effect: KeyboardPowerToolsFileEffect) {
        DispatchQueue.main.async { Self.enqueueFileEffect(effect) }
    }

    @MainActor
    private static func enqueueFileEffect(_ effect: KeyboardPowerToolsFileEffect) {
        let ownership = fileEffectCoordinator.enqueue(effect)
        guard fileEffectCoordinator.isActive(ownership) else { return }
        Task { @MainActor in await drainFileEffects(startingWith: ownership) }
    }

    @MainActor
    private static func drainFileEffects(startingWith initial: KeyboardPowerToolsFileEffectCoordinator.Ownership) async {
        var ownership = initial
        while true {
            switch ownership.effect {
            case .createTextFile:             _ = await FinderPowerToolsService().createTextFile(markdown: false)
            case .moveFinderSelectionToTrash: _ = await FinderPowerToolsService.moveFinderSelectionToTrash()
            case .prepareCut:                 _ = FinderPowerToolsService.shared.prepareCut()
            case .pasteCut:                   _ = await FinderPowerToolsService.shared.pasteCut()
            }
            guard let next = fileEffectCoordinator.complete(ownership) else { return }
            ownership = next
        }
    }
}

// MARK: - Window Actions

final class WindowActionService {
    private var activationObserver: NSObjectProtocol?
    private static var dockActivationSelection = DockPreviewActivationSelection()

    func startActivationObserver() {
        guard activationObserver == nil else { return }
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { notification in
            guard UserDefaults.standard.bool(forKey: PowerToolKeys.unminimizeOnActivation),
                  let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let selected = Self.dockActivationSelection.take(afterActivating: app.processIdentifier)
            Self.unminimizeWindows(of: app, firstOnly: false)
            if let selected, AXTools.windows(of: app).contains(where: { CFEqual($0, selected.element) }) {
                AXTools.perform(selected.element, kAXRaiseAction)
            }
        }
    }

    func stopActivationObserver() {
        if let activationObserver { NSWorkspace.shared.notificationCenter.removeObserver(activationObserver) }
        activationObserver = nil
        Self.dockActivationSelection = DockPreviewActivationSelection()
    }

    @MainActor
    static func activate(_ app: NSRunningApplication, selecting window: DockPreviewWindow) -> Bool {
        dockActivationSelection = DockPreviewActivationSelection()
        if !app.isActive, UserDefaults.standard.bool(forKey: PowerToolKeys.unminimizeOnActivation) {
            dockActivationSelection.prepare(window, processIdentifier: app.processIdentifier)
        }
        let appElement = AXUIElementCreateApplication(app.processIdentifier)
        let activated = AXTools.setBool(true, kAXFrontmostAttribute, on: appElement) || app.activate(options: [])
        if !activated { dockActivationSelection = DockPreviewActivationSelection() }
        return activated
    }

    private static func otherRegularApps(excluding pid: pid_t? = nil) -> [NSRunningApplication] {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        return NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && $0.processIdentifier != ownPID && $0.processIdentifier != pid
        }
    }

    static func hideAllWindows() {
        for app in otherRegularApps() { app.hide() }
    }

    static func isolateFrontWindow() -> PowerToolResult {
        guard let frontmost = NSWorkspace.shared.frontmostApplication else {
            return .warning("No frontmost app.")
        }
        for app in otherRegularApps(excluding: frontmost.processIdentifier) { app.hide() }
        guard let focusedWindow = AXTools.focusedWindow() else { return .success("Hid other apps.") }
        for window in AXTools.windows(of: frontmost) where !CFEqual(window, focusedWindow) {
            AXTools.setMinimized(true, for: window)
        }
        return .success("Isolated the front window.")
    }

    static func minimizeWindows(of app: NSRunningApplication? = nil) {
        for target in app.map({ [$0] }) ?? otherRegularApps() {
            for window in AXTools.windows(of: target) { AXTools.setMinimized(true, for: window) }
        }
    }

    static func hasVisibleWindow(of app: NSRunningApplication, messagingTimeout: Float? = nil) -> Bool {
        guard !app.isHidden else { return false }
        return AXTools.windows(of: app, messagingTimeout: messagingTimeout).contains {
            AXTools.minimizedState(of: $0) == false
        }
    }

    static func unminimizeWindows(of app: NSRunningApplication, firstOnly: Bool) {
        for window in AXTools.windows(of: app) where AXTools.isMinimized(window) {
            AXTools.setMinimized(false, for: window)
            AXTools.perform(window, kAXRaiseAction)
            if firstOnly { break }
        }
    }

    static func cycleWindows(of app: NSRunningApplication) {
        app.activate(options: [])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { KeyboardPoster.post(keyCode: 50, flags: .maskCommand) }
    }

    static func openNewWindow(for app: NSRunningApplication) {
        if !app.isActive { app.activate(options: []) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) {
            KeyboardPoster.post(keyCode: KeyboardPowerToolsKeyCode.n, flags: .maskCommand)
        }
    }

    static func fillOrRestore(window: AXUIElement) {
        let current = AXTools.frame(of: window)
        let screen = current.flatMap { frame in NSScreen.screens.first { $0.frame.intersects(frame) } } ?? NSScreen.main
        guard let screen else { return }
        if let previous = AXTools.takeRestoreFrame(for: window) {
            AXTools.setFrame(previous, for: window)
        } else if let current {
            AXTools.storeRestoreFrame(current, for: window)
            AXTools.setFrame(screen.visibleFrame, for: window)
        }
    }
}

// MARK: - Finder & System Actions

final class FinderPowerToolsService {
    static let shared = FinderPowerToolsService()

    private static let hexDigits = Array("0123456789abcdef".utf8)
    @MainActor private static var scriptCache: [String: NSAppleScript] = [:]

    private static let openSelectionScript = """
    tell application "Finder"
        set selectedItems to selection
        if selectedItems is {} then return "No Finder selection."
        open selectedItems
    end tell
    """
    private static let selectedFilesScript = """
    tell application "Finder"
        set selectedItems to selection as alias list
        set output to {}
        repeat with selectedItem in selectedItems
            set end of output to POSIX path of selectedItem
        end repeat
        return output
    end tell
    """
    private static let frontDirectoryScript = """
    tell application "Finder"
        if (count of Finder windows) > 0 then
            set targetFolder to target of front Finder window as alias
        else
            set targetFolder to path to desktop folder
        end if
        return POSIX path of targetFolder
    end tell
    """

    // Written on the main thread, read by the keyboard event-tap thread.
    private let cutItemsLock = NSLock()
    private var lockedCutItems: [URL] = []

    private(set) var cutItems: [URL] {
        get { cutItemsLock.withLock { lockedCutItems } }
        set { cutItemsLock.withLock { lockedCutItems = newValue } }
    }

    var hasCutSession: Bool { cutItemsLock.withLock { !lockedCutItems.isEmpty } }

    @MainActor
    private static func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @MainActor
    func createTextFile(markdown: Bool) async -> PowerToolResult {
        guard let directory = Self.frontFinderDirectory() else {
            return .failure("Could not find the current Finder folder.")
        }
        let ext = markdown ? "md" : "txt"
        let contents = markdown ? "# Untitled\n" : ""
        let output: (result: PowerToolResult, createdURL: URL?) = await PowerToolsEffectRunner.run {
            let url = Self.uniqueFileURL(in: directory, base: "Untitled", ext: ext)
            do {
                try contents.write(to: url, atomically: true, encoding: .utf8)
                return (.success("Created \(url.lastPathComponent)."), url)
            } catch {
                return (.failure("Could not create file: \(error.localizedDescription)"), nil)
            }
        }
        if let url = output.createdURL { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        return output.result
    }

    @MainActor
    func copySelectedPaths() -> PowerToolResult {
        let urls = Self.selectedFileURLs()
        guard !urls.isEmpty else { return .warning("No Finder selection.") }
        Self.copyToPasteboard(urls.map(\.path).joined(separator: "\n"))
        return .success("Copied \(plural(urls.count, "path")).")
    }

    @MainActor
    func copyChecksumSHA256() async -> PowerToolResult {
        let urls = Self.selectedFileURLs().filter { !$0.hasDirectoryPath }
        guard !urls.isEmpty else { return .warning("Select one or more files in Finder.") }
        let output: (result: PowerToolResult, text: String?) = await PowerToolsEffectRunner.run {
            var lines: [String] = []
            for url in urls {
                guard let digest = Self.sha256Hex(of: url) else {
                    return (.failure("Checksum failed for \(url.lastPathComponent)."), nil)
                }
                lines.append("\(digest)  \(url.path)")
            }
            return (.success("Copied SHA-256 for \(plural(urls.count, "file"))."), lines.joined(separator: "\n"))
        }
        if let text = output.text { Self.copyToPasteboard(text) }
        return output.result
    }

    /// Streams the file through CryptoKit in 1 MiB reads; nil when unreadable.
    static func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                hasher.update(data: chunk)
            }
        } catch { return nil }
        let digest = hasher.finalize()
        var hex = [UInt8]()
        hex.reserveCapacity(SHA256.byteCount * 2)
        for byte in digest {
            hex.append(hexDigits[Int(byte >> 4)])
            hex.append(hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: hex, as: UTF8.self)
    }

    @MainActor
    func openTerminalHere() async -> PowerToolResult {
        guard let directory = Self.frontFinderDirectory() else {
            return .failure("Could not find the current Finder folder.")
        }
        guard let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            return .failure("Could not open Terminal.")
        }
        do {
            _ = try await NSWorkspace.shared.open([directory], withApplicationAt: terminal,
                                                  configuration: NSWorkspace.OpenConfiguration())
            return .success("Opened Terminal in \(directory.lastPathComponent).")
        } catch {
            return .failure("Could not open Terminal.")
        }
    }

    @MainActor
    func chooseDestinationAndTransfer(copy: Bool) async -> PowerToolResult {
        let urls = Self.selectedFileURLs()
        guard !urls.isEmpty else { return .warning("No Finder selection.") }
        let panel = NSOpenPanel()
        panel.title = copy ? "Copy To" : "Move To"
        panel.prompt = copy ? "Copy" : "Move"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let destination = panel.url else {
            return .warning("Transfer cancelled.")
        }
        return await PowerToolsEffectRunner.run { Self.transfer(urls, to: destination, copy: copy) }
    }

    @MainActor
    func prepareCut() -> PowerToolResult {
        let urls = Self.selectedFileURLs()
        guard !urls.isEmpty else { return .warning("No Finder selection.") }
        cutItems = urls
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects(urls as [NSURL])
        return .success("Cut \(plural(urls.count, "item")).")
    }

    @MainActor
    func pasteCut() async -> PowerToolResult {
        let items = cutItems
        guard !items.isEmpty else { return .warning("Nothing to paste.") }
        guard let directory = Self.frontFinderDirectory() else {
            return .failure("Could not find the current Finder folder.")
        }
        let message = await PowerToolsEffectRunner.run { Self.transfer(items, to: directory, copy: false) }
        cutItems = []
        return message
    }

    @MainActor
    static func openFinderSelection() -> PowerToolResult {
        switch runAppleScript(openSelectionScript) {
        case .success(let output):
            let text = output.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            return text == "No Finder selection." ? .warning("No Finder selection.") : .success("Opened Finder selection.")
        case .failure(let message):
            return .failure("Could not open Finder selection: \(shortErrorText(message))")
        }
    }

    @MainActor
    static func moveFinderSelectionToTrash() async -> PowerToolResult {
        let urls = selectedFileURLs()
        return await PowerToolsEffectRunner.run { moveToTrash(urls) }
    }

    static func moveToTrash(
        _ urls: [URL],
        operation: ([ScanItem]) -> TrashService.Result = { TrashService.moveToTrash($0) }
    ) -> PowerToolResult {
        guard !urls.isEmpty else { return .warning("No Finder selection.") }
        let result = operation(urls.map { ScanItem(url: $0, size: 0) })
        if result.failures.isEmpty { return .success("Moved \(plural(result.trashed, "item")) to Trash.") }
        let summary = "Moved \(result.trashed) of \(urls.count) items to Trash."
        return result.trashed > 0 ? .warning(summary) : .failure(summary)
    }

    @MainActor
    private static func selectedFileURLs() -> [URL] {
        guard case .success(let descriptor) = runAppleScript(selectedFilesScript) else { return [] }
        return decodeSelectedFileURLs(from: descriptor)
    }

    /// Runs and caches constant Finder AppleScripts in-process (no `osascript` fork).
    @MainActor
    private static func runAppleScript(_ source: String) -> AppleScriptOutcome {
        let script: NSAppleScript
        if let cached = scriptCache[source] {
            script = cached
        } else if let compiled = NSAppleScript(source: source) {
            scriptCache[source] = compiled
            script = compiled
        } else {
            return .failure("")
        }
        var error: NSDictionary?
        let descriptor = script.executeAndReturnError(&error)
        if let error { return .failure(error[NSAppleScript.errorMessage] as? String ?? "") }
        return .success(descriptor)
    }

    private enum AppleScriptOutcome {
        case success(NSAppleEventDescriptor)
        case failure(String)
    }

    static func decodeSelectedFileURLs(from descriptor: NSAppleEventDescriptor) -> [URL] {
        guard descriptor.descriptorType == typeAEList, descriptor.numberOfItems > 0 else { return [] }
        let stringTypes: [DescType] = [typeChar, typeUnicodeText, typeUTF8Text, typeUTF16ExternalRepresentation]
        return (1...descriptor.numberOfItems).compactMap { index in
            guard let item = descriptor.atIndex(index),
                  stringTypes.contains(item.descriptorType),
                  let path = item.stringValue else { return nil }
            return URL(fileURLWithPath: path)
        }
    }

    @MainActor
    private static func frontFinderDirectory() -> URL? {
        guard case .success(let output) = runAppleScript(frontDirectoryScript),
              let path = output.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path)
    }

    private static func transfer(_ urls: [URL], to destination: URL, copy: Bool) -> PowerToolResult {
        var failures = 0, skipped = 0
        let destinationDirectory = destination.standardizedFileURL.resolvingSymlinksInPath()
        for source in urls {
            if !copy, source.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath() == destinationDirectory {
                skipped += 1
                continue
            }
            let target = uniqueFileURL(in: destination,
                                       base: source.deletingPathExtension().lastPathComponent,
                                       ext: source.pathExtension.isEmpty ? nil : source.pathExtension)
            do {
                if copy { try FileManager.default.copyItem(at: source, to: target) }
                else { try FileManager.default.moveItem(at: source, to: target) }
            } catch {
                failures += 1
            }
        }
        let verb = copy ? "Copied" : "Moved"
        if failures == 0, skipped == 0 { return .success("\(verb) \(plural(urls.count, "item")).") }
        let completed = urls.count - failures - skipped
        var parts = ["\(verb) \(plural(completed, "item"))"]
        if skipped > 0 { parts.append("\(skipped) already there") }
        if failures > 0 { parts.append("\(failures) failed") }
        let text = parts.joined(separator: "; ") + "."
        return failures > 0 ? .warning(text) : .success(text)
    }

    private static func uniqueFileURL(in directory: URL, base: String, ext: String?) -> URL {
        let fm = FileManager.default
        let suffix = ext.map { ".\($0)" } ?? ""
        var candidate = directory.appendingPathComponent("\(base)\(suffix)")
        var index = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = directory.appendingPathComponent("\(base) \(index)\(suffix)")
            index += 1
        }
        return candidate
    }
}

private struct PowerToolsTrashRootResolver: TrashRootResolving {
    let root: URL
    func trashRoots() -> [URL] { [root] }
}

final class SystemPowerToolsService {
    @MainActor
    func clearClipboard() -> PowerToolResult {
        NSPasteboard.general.clearContents()
        return .success("Cleared the clipboard.")
    }

    @MainActor
    func sleepDisplays() async -> PowerToolResult {
        await PowerToolsEffectRunner.run {
            let result = Shell.run("/usr/bin/pmset", ["displaysleepnow"])
            return result.status == 0
                ? .success("Put displays to sleep.")
                : .failure("Could not sleep displays: \(shortErrorText(result.output))")
        }
    }

    @MainActor
    func ejectAllDisks() async -> PowerToolResult {
        await PowerToolsEffectRunner.run {
            let keys: [URLResourceKey] = [.volumeIsRemovableKey, .volumeIsEjectableKey, .volumeNameKey]
            let keySet = Set(keys)
            let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys,
                                                             options: [.skipHiddenVolumes]) ?? []
            var ejected = 0, failed = 0
            for url in urls {
                let values = try? url.resourceValues(forKeys: keySet)
                guard values?.volumeIsEjectable == true || values?.volumeIsRemovable == true else { continue }
                do { try NSWorkspace.shared.unmountAndEjectDevice(at: url); ejected += 1 }
                catch { failed += 1 }
            }
            if ejected == 0 && failed == 0 { return .warning("No ejectable disks found.") }
            return failed == 0
                ? .success("Ejected \(plural(ejected, "disk")).")
                : .warning("Ejected \(ejected); \(failed) failed.")
        }
    }

    @MainActor
    func emptyTrash() async -> PowerToolResult {
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash")
        return await PowerToolsEffectRunner.run {
            let contents: [URL]
            do {
                contents = try FileManager.default.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil, options: [])
            } catch {
                return .failure("Could not read the Trash: \(error.localizedDescription)")
            }
            guard !contents.isEmpty else { return .warning("Trash is already empty.") }
            let result = TrashService.clean(contents.map { ScanItem(url: $0, size: 0) },
                                            rootResolver: PowerToolsTrashRootResolver(root: trash))
            if result.failures.isEmpty { return .success("Emptied \(plural(result.removed, "Trash item")).") }
            let first = result.failures[0]
            let message = "Could not empty \(plural(result.failures.count, "Trash item")) (\(first.url.lastPathComponent): \(first.message))."
            return result.removed > 0 ? .warning("Emptied \(result.removed); \(message)") : .failure(message)
        }
    }
}

private func plural(_ count: Int, _ noun: String) -> String {
    "\(count) \(noun)\(count == 1 ? "" : "s")"
}

private func shortErrorText(_ output: String) -> String {
    let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
    return trimmed.isEmpty ? "unknown error" : trimmed
}

// MARK: - Accessibility Helpers

enum AXTools {
    private struct RestoreFrame {
        let window: AXUIElement
        let frame: CGRect
    }

    private static var restoreFrames: [RestoreFrame] = []
    private static let windowIDFunction: AXUIElementGetWindowFunction? = {
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow")
            .map { unsafeBitCast($0, to: AXUIElementGetWindowFunction.self) }
    }()

    static var supportsWindowID: Bool { windowIDFunction != nil }

    /// Longest AX message wait permitted from an event-tap callback.
    static let eventTapMessagingTimeout: Float = 0.05

    @discardableResult
    static func bounded(_ element: AXUIElement, _ timeout: Float?) -> AXUIElement {
        if let timeout { AXUIElementSetMessagingTimeout(element, timeout) }
        return element
    }

    static func unbounded(_ element: AXUIElement) {
        AXUIElementSetMessagingTimeout(element, 0)
    }

    static func element(at point: CGPoint, inApplication processIdentifier: pid_t,
                        messagingTimeout: Float? = nil) -> AXUIElement? {
        let app = bounded(AXUIElementCreateApplication(processIdentifier), messagingTimeout)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &element) == .success,
              let element else { return nil }
        return bounded(element, messagingTimeout)
    }

    static func runningApplication(for element: AXUIElement) -> NSRunningApplication? {
        var pid: pid_t = 0
        return AXUIElementGetPid(element, &pid) == .success ? NSRunningApplication(processIdentifier: pid) : nil
    }

    static func windows(of app: NSRunningApplication, messagingTimeout: Float? = nil) -> [AXUIElement] {
        let appElement = bounded(AXUIElementCreateApplication(app.processIdentifier), messagingTimeout)
        return array(appElement, kAXWindowsAttribute).map { bounded($0, messagingTimeout) }
    }

    static func children(of element: AXUIElement) -> [AXUIElement] {
        array(element, kAXChildrenAttribute)
    }

    static func focusedElement(of element: AXUIElement) -> AXUIElement? {
        value(element, kAXFocusedUIElementAttribute, as: AXUIElement.self)
    }

    @discardableResult
    static func setBool(_ value: Bool, _ attribute: String, on element: AXUIElement) -> Bool {
        AXUIElementSetAttributeValue(element, attribute as CFString, value as CFBoolean) == .success
    }

    /// Walks `element` and its `kAXParentAttribute` chain with cycle detection,
    /// returning the first element satisfying `predicate` (within `maxDepth` steps).
    static func firstAncestor(of element: AXUIElement, maxDepth: Int = .max,
                              messagingTimeout: Float? = nil,
                              matching predicate: (AXUIElement) -> Bool) -> AXUIElement? {
        var current: AXUIElement? = element
        var visited: [AXUIElement] = []
        var steps = 0
        while let candidate = current, steps < maxDepth {
            guard !visited.contains(where: { CFEqual($0, candidate) }) else { return nil }
            visited.append(candidate)
            bounded(candidate, messagingTimeout)
            if predicate(candidate) { return candidate }
            current = parent(of: candidate)
            steps += 1
        }
        return nil
    }

    static func windowID(of window: AXUIElement) -> CGWindowID? {
        guard let windowIDFunction else { return nil }
        var windowID: CGWindowID = 0
        return windowIDFunction(window, &windowID) == .success ? windowID : nil
    }

    static func focusedWindow() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return value(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute, as: AXUIElement.self)
    }

    static func reportsFrontmost(_ app: NSRunningApplication, messagingTimeout: Float? = nil) -> Bool {
        let appElement = bounded(AXUIElementCreateApplication(app.processIdentifier), messagingTimeout)
        return answer(appElement, kAXFrontmostAttribute).bool == true
    }

    /// True only when Finder confirms it is active and focus is outside text entry.
    /// Any unanswered/timed-out query returns false so the key passes through.
    static func canHandleFinderFileShortcut(in app: NSRunningApplication, messagingTimeout: Float? = nil) -> Bool {
        let appElement = bounded(AXUIElementCreateApplication(app.processIdentifier), messagingTimeout)
        guard answer(appElement, kAXFrontmostAttribute).bool == true else { return false }
        let focused = answer(appElement, kAXFocusedUIElementAttribute)
        if focused.isUnanswered { return false }
        guard let focusedElement = focused.element else { return true }
        return isTextEntryElement(focusedElement, messagingTimeout: messagingTimeout) == false
    }

    static func window(containing element: AXUIElement, messagingTimeout: Float? = nil) -> AXUIElement? {
        if let window = value(element, kAXWindowAttribute, as: AXUIElement.self) { return window }
        guard let start = parent(of: element) else { return nil }
        return firstAncestor(of: start, maxDepth: 8, messagingTimeout: messagingTimeout) {
            string($0, kAXRoleAttribute) == kAXWindowRole
        }
    }

    static func missionControlGroup(messagingTimeout: Float? = nil) -> AXUIElement? {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else {
            return nil
        }
        let dockElement = bounded(AXUIElementCreateApplication(dock.processIdentifier), messagingTimeout)
        return children(of: dockElement).first { string(bounded($0, messagingTimeout), "AXIdentifier") == "mc" }
    }

    @discardableResult
    static func close(window: AXUIElement) -> Bool {
        if let button = value(window, kAXCloseButtonAttribute, as: AXUIElement.self),
           perform(button, kAXPressAction) { return true }
        return perform(window, "AXClose")
    }

    static func setMinimized(_ minimized: Bool, for window: AXUIElement) {
        setBool(minimized, kAXMinimizedAttribute, on: window)
    }

    static func isMinimized(_ window: AXUIElement) -> Bool {
        value(window, kAXMinimizedAttribute, as: Bool.self) ?? false
    }

    /// Nil when unanswered; missing attribute means not minimized.
    static func minimizedState(of window: AXUIElement) -> Bool? {
        let minimized = answer(window, kAXMinimizedAttribute)
        return minimized.isUnanswered ? nil : (minimized.bool ?? false)
    }

    @discardableResult
    static func perform(_ element: AXUIElement, _ action: String) -> Bool {
        AXUIElementPerformAction(element, action as CFString) == .success
    }

    static func frame(of window: AXUIElement) -> CGRect? {
        guard let posVal = value(window, kAXPositionAttribute, as: AXValue.self),
              let sizeVal = value(window, kAXSizeAttribute, as: AXValue.self) else { return nil }
        var pos = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(posVal, .cgPoint, &pos), AXValueGetValue(sizeVal, .cgSize, &size) else { return nil }
        return CGRect(origin: pos, size: size)
    }

    static func setFrame(_ frame: CGRect, for window: AXUIElement) {
        var origin = frame.origin, size = frame.size
        guard let pos = AXValueCreate(.cgPoint, &origin), let axSize = AXValueCreate(.cgSize, &size) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, pos)
        AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, axSize)
    }

    static func takeRestoreFrame(for window: AXUIElement) -> CGRect? {
        guard let index = restoreFrames.firstIndex(where: { CFEqual($0.window, window) }) else { return nil }
        return restoreFrames.remove(at: index).frame
    }

    static func storeRestoreFrame(_ frame: CGRect, for window: AXUIElement) {
        restoreFrames.removeAll { CFEqual($0.window, window) }
        restoreFrames.append(RestoreFrame(window: window, frame: frame))
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        value(element, attribute, as: String.self)
    }

    static func parent(of element: AXUIElement) -> AXUIElement? {
        value(element, kAXParentAttribute, as: AXUIElement.self)
    }

    static func fileURL(of element: AXUIElement) -> URL? {
        let url = value(element, kAXURLAttribute, as: URL.self)
            ?? string(element, kAXURLAttribute).flatMap(URL.init(string:))
        return url?.isFileURL == true ? url : nil
    }

    private static let textRoles: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]
    private static let textSubroles: Set<String> = ["AXSearchField", "AXSecureTextField"]

    private static func isTextEntryElement(_ element: AXUIElement, messagingTimeout: Float?) -> Bool? {
        var current: AXUIElement? = element
        for _ in 0..<6 {
            guard let candidate = current else { break }
            bounded(candidate, messagingTimeout)
            let role = answer(candidate, kAXRoleAttribute)
            let subrole = answer(candidate, kAXSubroleAttribute)
            guard !role.isUnanswered, !subrole.isUnanswered else { return nil }
            if role.string.map(textRoles.contains) == true || subrole.string.map(textSubroles.contains) == true {
                return true
            }
            let parent = answer(candidate, kAXParentAttribute)
            guard !parent.isUnanswered else { return nil }
            current = parent.element
        }
        return false
    }

    private static func array(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        value(element, attribute, as: [AXUIElement].self) ?? []
    }

    private static func value<T>(_ element: AXUIElement, _ attribute: String, as type: T.Type) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? T
    }

    private enum Answer {
        case value(CFTypeRef), missing, unanswered
        var isUnanswered: Bool { if case .unanswered = self { true } else { false } }
        var string: String? { if case .value(let v) = self { v as? String } else { nil } }
        var bool: Bool? { if case .value(let v) = self { v as? Bool } else { nil } }
        var element: AXUIElement? {
            guard case .value(let v) = self, CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
            return (v as! AXUIElement)
        }
    }

    private static func answer(_ element: AXUIElement, _ attribute: String) -> Answer {
        var value: CFTypeRef?
        switch AXUIElementCopyAttributeValue(element, attribute as CFString, &value) {
        case .success: return value.map(Answer.value) ?? .missing
        case .noValue, .attributeUnsupported: return .missing
        default: return .unanswered
        }
    }
}
