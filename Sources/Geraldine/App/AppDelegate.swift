import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarController: MenuBarController?
    /// macOS is quitting Geraldine to log out, restart, or shut down; the user did not quit it.
    private(set) var isLogoutOrRestart = false
    /// Launch at login turned out to be off, so the saved Keep Awake session waits for the next launch.
    private var keepsSessionOnQuit = false

    /// True when an Apple Event carries the `lgit` (`keyAELaunchedAsLogInItem`) mark
    /// macOS attaches to login-item launches (`oapp`) and reopens (`rapp`).
    static func isLoginItemAppleEvent(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let prop = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData)) else { return false }
        let mark = OSType(keyAELaunchedAsLogInItem)
        return prop.typeCodeValue == mark || prop.enumCodeValue == mark
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // The bundle starts as an agent so menu-bar-only never flashes a Dock icon.
        AppShape.load().applyActivationPolicy(to: NSApp)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let launchedAsLoginItem = Self.isLoginItemAppleEvent(NSAppleEventManager.shared().currentAppleEvent)
        let state = AppState.shared
        // Before anything else, so the Mac is held awake as early as possible.
        state.resumeKeepAwake()
        // A login start may create no window, and then no window reports that none is visible.
        if launchedAsLoginItem { state.refreshMainWindowVisibility() }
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
        Task { [weak self] in
            let agentOutlivedLoginItem = await LaunchAtLogin.syncEarlyLoginAgent()
            if launchedAsLoginItem, agentOutlivedLoginItem { self?.quitKeepingSession() }
        }
        // SwiftUI restores the Window scene as visible; hide on the next turn for menu-bar-only.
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

    /// Someone removed Geraldine from the login items in System Settings, and the early-login agent,
    /// gone by now, opened it one last time.
    private func quitKeepingSession() {
        keepsSessionOnQuit = true
        NSApp.terminate(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        ControlHost.shared.stop()
        let state = AppState.shared
        state.updates.stop()
        state.monitor.stop()
        state.monitor.flushHistory()
        state.keepAwake.shutdown(keepingSession: isLogoutOrRestart || keepsSessionOnQuit)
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
