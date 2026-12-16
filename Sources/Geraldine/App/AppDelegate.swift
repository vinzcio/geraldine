import AppKit

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var menuBarController: MenuBarController?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // The bundle starts as an agent so menu-bar-only never flashes a Dock icon.
        AppShape.load().applyActivationPolicy(to: NSApp)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let state = AppState.shared
        state.applyActivationPolicy()
        state.refreshFullDiskAccess()
        state.resumeAfterUpdateRelaunch()
        state.monitor.start()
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
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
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

    func applicationWillTerminate(_ notification: Notification) {
        ControlHost.shared.stop()
        let state = AppState.shared
        state.updates.stop()
        state.monitor.stop()
        state.monitor.flushHistory()
        state.keepAwake.shutdown()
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
