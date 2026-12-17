import SwiftUI
import AppKit
import Combine

/// How the app presents itself. Switchable at runtime from Settings.
enum AppShape: String, CaseIterable, Identifiable {
    case menuBarAndWindow, menuBarOnly, windowOnly

    var id: String { rawValue }
    var label: String { metadata.label }
    var detail: String { metadata.detail }
    var systemImage: String { metadata.icon }
    var showsMenuBar: Bool { self != .windowOnly }
    var showsDock: Bool { self != .menuBarOnly }
    var activationPolicy: NSApplication.ActivationPolicy { showsDock ? .regular : .accessory }
    /// Menu-bar-only must not order the dashboard window on screen on reopen.
    var showsMainWindowOnReopen: Bool { self != .menuBarOnly }

    private var metadata: (label: String, detail: String, icon: String) {
        switch self {
        case .menuBarAndWindow:
            ("Menu Bar And Dock", "Shows the menu bar monitor and keeps Geraldine in the Dock.", "menubar.dock.rectangle")
        case .menuBarOnly:
            ("Menu Bar Only", "Shows the menu bar monitor. The full window can open without adding a Dock icon.", "menubar.rectangle")
        case .windowOnly:
            ("Dock Only", "Shows Geraldine in the Dock without a menu bar item.", "macwindow")
        }
    }

    static func load(from defaults: UserDefaults = .standard) -> AppShape {
        defaults.string(forKey: "appShape").flatMap(AppShape.init(rawValue:)) ?? .menuBarAndWindow
    }

    @MainActor
    func applyActivationPolicy(to application: NSApplication) {
        guard application.activationPolicy() != activationPolicy else { return }
        application.setActivationPolicy(activationPolicy)
    }
}

enum MainWindowRevealPolicy {
    static func shouldHideRestoredWindow(
        shape: AppShape,
        userRequested: Bool,
        launchedAsLoginItem: Bool = false
    ) -> Bool {
        !userRequested && (shape == .menuBarOnly || launchedAsLoginItem)
    }
}

@MainActor
final class AppState: ObservableObject {
    static let shared = AppState()

    let monitor = SystemMonitor(performInitialRefresh: false)
    let network = NetworkMonitor()
    let devices = DeviceMonitor()
    let layout = WidgetLayoutStore()
    let keepAwake = KeepAwakeController()
    let appearance = SystemAppearanceController()
    let powerTools = PowerToolsController()
    let calendar = CalendarSettingsStore()
    let aiUsage = AIUsageMonitor()
    let usageHistory = AIUsageHistoryMonitor()
    let updates = AppUpdateController()
    let hardware = HardwareInfo.current

    /// Plain storage (not @Published): changes only with `selection`, avoiding mid-update re-entry.
    private(set) var previousSelection: Module = .dashboard
    private(set) var navigationDirection = 1
    @Published var selection: Module? = .dashboard {
        didSet {
            guard let newSelection = selection, newSelection != oldValue else { return }
            let oldSelection = oldValue ?? previousSelection
            previousSelection = oldSelection
            navigationDirection = newSelection.navigationIndex >= oldSelection.navigationIndex ? 1 : -1
        }
    }
    @Published private(set) var hasFullDiskAccess = false
    @Published private(set) var hasAccessibility = false
    @Published private(set) var mainWindowVisible = true
    /// Window exists on screen (regardless of occlusion); false unmounts the shell.
    @Published private(set) var mainWindowPresented = true
    @Published private(set) var menuBarPopoverVisible = false
    @Published var activitySection: ActivitySection = .cpu
    @Published private(set) var activityNavigationID = UUID()
    @Published var showsCommandSearch = false

    func navigateToActivity(_ section: ActivitySection) {
        activitySection = section
        activityNavigationID = UUID()
        selection = .activity
    }

    @Published var appShape: AppShape {
        didSet {
            UserDefaults.standard.set(appShape.rawValue, forKey: "appShape")
            applyActivationPolicy()
            updateMonitorDemand()
            if !appShape.showsMainWindowOnReopen {
                mainWindowRevealRequested = false
                hideInitialWindowIfNeeded()
            }
        }
    }

    weak var mainWindow: NSWindow?
    /// Opens the SwiftUI main window scene when login-item startup left no window created yet.
    var openMainWindowScene: (() -> Void)?
    private var mainWindowRevealRequested = false
    private var launchedAsLoginItem = false
    private var windowVisibilityObservers: [NSObjectProtocol] = []
    private var windowVisibilityCancellable: AnyCancellable?
    private var aiUsageAccountsCancellable: AnyCancellable?
    private var aiUsageLayoutCancellable: AnyCancellable?
    private var monitorDemandObservation: MonitorDemandObservation?

    private init() {
        appShape = AppShape.load()
        let startsVisible = appShape != .menuBarOnly
        mainWindowVisible = startsVisible
        mainWindowPresented = startsVisible
        observeAIUsageLayout()
        monitorDemandObservation = MonitorDemandObservation(layout: layout, monitor: monitor) { [weak self] in
            self?.updateMonitorDemand()
        }
        updateMonitorDemand()
    }

    private func updateMonitorDemand() {
        let menuBarKind = layout.menuBarKind(hasBattery: monitor.hasBattery)
        monitor.setDemand(MonitorDemand(
            showsThermal: menuBarPopoverVisible || mainWindowPresented
                || (appShape.showsMenuBar && menuBarKind == .temperature),
            showsGPU: true
        ))
    }

    // MARK: - Presentation

    func applyActivationPolicy() { appShape.applyActivationPolicy(to: NSApp) }

    func bind(window: NSWindow) {
        guard mainWindow !== window else { return }
        let isInitialBind = mainWindow == nil
        removeWindowVisibilityObservers()
        mainWindow = window
        window.isReleasedWhenClosed = false
        window.isRestorable = appShape != .menuBarOnly
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        observeVisibility(of: window)
        if isInitialBind { hideInitialWindowIfNeeded() }
        applyActivationPolicy()
        refreshMainWindowVisibility()
    }

    func noteLaunchedAsLoginItem() {
        launchedAsLoginItem = true
        hideInitialWindowIfNeeded()
        refreshMainWindowVisibility()
    }

    func hideInitialWindowIfNeeded() {
        guard let window = mainWindow,
              MainWindowRevealPolicy.shouldHideRestoredWindow(
                  shape: appShape, userRequested: mainWindowRevealRequested, launchedAsLoginItem: launchedAsLoginItem
              ) else {
            return
        }
        window.orderOut(nil)
        refreshMainWindowVisibility()
    }

    func showMainWindow() {
        mainWindowRevealRequested = true
        applyActivationPolicy()
        NSApp.activate(ignoringOtherApps: true)
        if let mainWindow {
            mainWindow.makeKeyAndOrderFront(nil)
        } else {
            openMainWindowScene?()
        }
        refreshMainWindowVisibility()
    }

    func open(_ module: Module) {
        selection = module
        showMainWindow()
    }

    func refreshFullDiskAccess() { hasFullDiskAccess = Permissions.hasFullDiskAccess() }
    func refreshAccessibility() { hasAccessibility = Permissions.hasAccessibilityAccess() }

    func refreshPermissions() {
        refreshFullDiskAccess()
        refreshAccessibility()
    }

    // MARK: - Updates

    /// An update hands its session over; a power cut, restart, or crash leaves it saved.
    func resumeKeepAwake() {
        if let session = updates.consumeRelaunchHandoff()?.keepAwake { keepAwake.resume(session) }
        keepAwake.resumeInterruptedSession()
    }

    func startUpdates() {
        let changes = Publishers.Merge3(
            $mainWindowPresented.map { _ in () },
            $menuBarPopoverVisible.map { _ in () },
            keepAwake.$isPaused.map { _ in () }
        )
        updates.start(
            installContext: { [unowned self] in
                AppUpdateInstallContext(
                    mainWindowPresented: mainWindowPresented,
                    menuBarPopoverVisible: menuBarPopoverVisible,
                    keepAwakePaused: keepAwake.isActive && keepAwake.isPaused
                )
            },
            keepAwakeHandoff: { [unowned self] in keepAwake.relaunchHandoff() },
            contextChanges: changes.eraseToAnyPublisher()
        )
    }

    func setMenuBarPopoverVisible(_ isVisible: Bool) {
        menuBarPopoverVisible = isVisible
        updateMonitorDemand()
        if isVisible {
            aiUsage.refreshIfStale()
            appearance.refresh()
        }
    }

    func connectAIUsage(_ identity: AIUsageIdentity) {
        layout.setShown(.aiUsage(identity), true)
        aiUsage.connect(identity)
    }

    func disconnectAIUsage(_ identity: AIUsageIdentity) {
        layout.setShown(.aiUsage(identity), false)
        aiUsage.disconnect(identity)
    }

    /// Observe accounts before layout so newly discovered logins receive a tile first;
    /// `@Published` delivers during `willSet`, so sinks read the delivered value directly.
    private func observeAIUsageLayout() {
        aiUsageAccountsCancellable = aiUsage.$accounts.sink { [weak self] accounts in
            self?.layout.ensureAIUsageIdentities(accounts.map(\.identity))
        }
        aiUsageLayoutCancellable = layout.$items.sink { [weak self] items in
            let shown = Set(items.compactMap { item -> AIUsageIdentity? in
                guard item.isShown, case .aiUsage(let identity) = item.kind else { return nil }
                return identity
            })
            self?.aiUsage.syncShownIdentities(shown)
        }
    }

    private func observeVisibility(of window: NSWindow) {
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification
        ]
        windowVisibilityObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshMainWindowVisibility() }
            }
        }
        windowVisibilityCancellable = window.publisher(for: \.isVisible, options: [.initial, .new])
            .sink { [weak self] _ in Task { @MainActor in self?.refreshMainWindowVisibility() } }
    }

    private func removeWindowVisibilityObservers() {
        windowVisibilityObservers.forEach { NotificationCenter.default.removeObserver($0) }
        windowVisibilityObservers.removeAll()
        windowVisibilityCancellable?.cancel()
        windowVisibilityCancellable = nil
    }

    private func refreshMainWindowVisibility() {
        defer { updateMonitorDemand() }
        guard let mainWindow else {
            mainWindowVisible = false
            mainWindowPresented = false
            return
        }
        if MainWindowRevealPolicy.shouldHideRestoredWindow(
            shape: appShape, userRequested: mainWindowRevealRequested, launchedAsLoginItem: launchedAsLoginItem
        ) {
            if mainWindow.isVisible { mainWindow.orderOut(nil) }
            if mainWindowPresented { mainWindowPresented = false }
            mainWindowVisible = false
            return
        }
        let presented = mainWindow.isVisible && !mainWindow.isMiniaturized
        if mainWindowPresented != presented { mainWindowPresented = presented }
        mainWindowVisible = presented && mainWindow.occlusionState.contains(.visible)
    }
}
