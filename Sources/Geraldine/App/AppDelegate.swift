import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarController: MenuBarController?
    /// macOS is quitting Geraldine to log out, restart, or shut down; the user did not quit it.
    private(set) var isLogoutOrRestart = false
    /// Aborting an unauthorized login-item launch must not touch the saved Keep Awake session.
    private(set) var preservesKeepAwakeSessionOnTerminate = false
    private var didStartServices = false

    /// True when an Apple Event carries the `lgit` (`keyAELaunchedAsLogInItem`) mark
    /// macOS attaches to login-item launches (`oapp`) and reopens (`rapp`).
    static func isLoginItemAppleEvent(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let prop = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) else { return false }
        let mark = OSType(keyAELaunchedAsLogInItem)
        return prop.typeCodeValue == mark || prop.enumCodeValue == mark
    }

    /// When someone removes Geraldine from Login Items in System Settings instead of in
    /// Geraldine, the early-login agent can still open the app once. Stop before touching
    /// Keep Awake and unregister the stale agent so off stays off.
    func shouldAbortDisabledLoginLaunch(
        event: NSAppleEventDescriptor? = NSAppleEventManager.shared().currentAppleEvent,
        isLaunchAtLoginEnabled: () -> Bool = { LaunchAtLogin.isEnabled },
        unregisterEarlyAgent: () -> Void = { LaunchAtLogin.unregisterEarlyLoginAgent() }
    ) -> Bool {
        guard Self.isLoginItemAppleEvent(event) else { return false }
        guard !isLaunchAtLoginEnabled() else { return false }
        unregisterEarlyAgent()
        preservesKeepAwakeSessionOnTerminate = true
        return true
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // The bundle starts as an agent so menu-bar-only never flashes a Dock icon.
        AppShape.load().applyActivationPolicy(to: NSApp)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchEvent = NSAppleEventManager.shared().currentAppleEvent
        let launchedAsLoginItem = Self.isLoginItemAppleEvent(launchEvent)
        if shouldAbortDisabledLoginLaunch(event: launchEvent) {
            NSApp.terminate(nil)
            return
        }
        didStartServices = true

        let state = AppState.shared
        // Bring Keep Awake back before other startup work; update handoff still goes first.
        state.resumeKeepAwake()
        if launchedAsLoginItem { state.noteLaunchedAsLoginItem() }
        state.applyActivationPolicy()
        state.refreshPermissions()
        state.monitor.start()
        if state.monitor.lastRefreshAt == nil { state.monitor.refresh() }
        state.network.start()
        state.devices.start()
        state.appearance.start()
        state.powerTools.start()
        state.aiUsage.start()
        state.usageHistory.start()
        menuBarController = MenuBarController(state: state)
        // Best-effort: a failed socket bind must never interrupt the app.
        ControlHost.shared.start()
        state.startUpdates()
        LaunchAtLogin.reconcileEarlyLoginAgentInBackground(knownMainAppEnabled: launchedAsLoginItem ? true : nil)
        // SwiftUI restores the Window scene as visible; hide on the next turn when needed.
        DispatchQueue.main.async { AppState.shared.hideInitialWindowIfNeeded() }

        #if DEBUG
        applyDebugLaunchArguments(state: state)
        #endif
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls where AppState.shared.keepAwake.handle(url: url) { return }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        let state = AppState.shared
        state.applyActivationPolicy()
        state.refreshPermissions()
        state.network.refreshNameAccess()
        state.keepAwake.refreshIdleActivityAccess()
        state.appearance.refresh()
        state.powerTools.refreshAccessibility()
        state.aiUsage.refreshIfStale()
        state.usageHistory.refreshIfStale()
        LaunchAtLogin.reconcileEarlyLoginAgentInBackground(fresh: true)
    }

    /// Menu-bar-only stays in the menu bar extra on reopen instead of mounting the dashboard window.
    /// A login-item reopen (`lgit`) must never reveal the window or take focus in any app shape.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if Self.isLoginItemAppleEvent(NSAppleEventManager.shared().currentAppleEvent) { return false }
        let state = AppState.shared
        state.applyActivationPolicy()
        if state.appShape.showsMainWindowOnReopen {
            state.showMainWindow()
        } else {
            state.hideInitialWindowIfNeeded()
        }
        state.refreshFullDiskAccess()
        return state.appShape.showsMainWindowOnReopen
    }

    /// Closing the full window hides it; Quit is the explicit way to end Geraldine.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Quit and ⌘Q give no reason. The event is already gone by `applicationWillTerminate`.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let reason = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.typeCodeValue
        isLogoutOrRestart = [kAEReallyLogOut, kAERestart, kAEShutDown].contains { OSType($0) == reason }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard didStartServices else {
            if !preservesKeepAwakeSessionOnTerminate {
                AppState.shared.keepAwake.shutdown(keepingSession: isLogoutOrRestart)
            }
            return
        }
        ControlHost.shared.stop()
        let state = AppState.shared
        state.updates.stop()
        state.monitor.stop()
        state.monitor.flushHistory()
        state.keepAwake.shutdown(keepingSession: isLogoutOrRestart || preservesKeepAwakeSessionOnTerminate)
        state.appearance.stop()
        state.powerTools.stop()
        state.aiUsage.stop()
        state.usageHistory.stop()
    }

    #if DEBUG
    private func applyDebugLaunchArguments(state: AppState) {
        let args = CommandLine.arguments
        if let value = argumentValue(after: "--appearance", in: args) {
            if value == "dark" { NSApp.appearance = NSAppearance(named: .darkAqua) }
            else if value == "light" { NSApp.appearance = NSAppearance(named: .aqua) }
        }
        if let raw = argumentValue(after: "--open-module", in: args), let module = Module(rawValue: raw) {
            DispatchQueue.main.async {
                state.selection = module
                state.showMainWindow()
                if args.contains("--wide") {
                    state.mainWindow?.setContentSize(NSSize(width: 1280, height: 820))
                    state.mainWindow?.center()
                }
            }
        }
    }

    private func argumentValue(after flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        return args[index + 1]
    }
    #endif
}
