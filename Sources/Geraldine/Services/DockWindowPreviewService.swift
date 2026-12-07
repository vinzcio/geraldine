import AppKit

enum DockPreviewWindowRefreshAction: Equatable {
    case keepCurrentPresentation, dismissCurrentPresentation, replaceCurrentPresentation
}

enum DockPreviewWindowRefreshPolicy {
    static func action(refreshedProcessIdentifier: pid_t, presentedProcessIdentifier: pid_t?,
                       windowsAreEmpty: Bool, snapshotsAreEquivalent: Bool) -> DockPreviewWindowRefreshAction {
        guard presentedProcessIdentifier == refreshedProcessIdentifier else { return .keepCurrentPresentation }
        if windowsAreEmpty { return .dismissCurrentPresentation }
        return snapshotsAreEquivalent ? .keepCurrentPresentation : .replaceCurrentPresentation
    }
}

@MainActor
final class DockWindowPreviewService {
    private struct DisplaySnapshot {
        struct Screen {
            let frame: CGRect
            let visibleFrame: CGRect
            let backingScaleFactor: CGFloat
        }
        let primaryScreenMaxY: CGFloat
        let screens: [Screen]
    }

    private struct Presentation {
        let itemFrame: CGRect
        let quartzItemFrame: CGRect
        let edge: DockPreviewEdge
        let session: DockWindowPreviewSession
    }

    private var globalMonitor: Any?
    private var localMonitor: Any?
    private lazy var pointerTap = EventTapService(
        mask: CGEventMask(1 << CGEventType.mouseMoved.rawValue),
        options: .listenOnly
    ) { [weak self] type, event in
        if type == .mouseMoved { self?.handlePointerMoved(fromQuartz: event.location) }
        return false
    }
    private var workspaceObservers: [NSObjectProtocol] = []
    private var screenObserver: NSObjectProtocol?
    private var captureTask: Task<Void, Never>?
    private var presentation: Presentation?
    private let panel = DockWindowPreviewPanelController()
    private let lookupQueue = DispatchQueue(label: "com.vincent.geraldine.dock-window-lookup", qos: .userInitiated)
    private let windowSnapshotQueue = DispatchQueue(
        label: "com.vincent.geraldine.dock-window-snapshots", qos: .utility, attributes: .concurrent
    )
    private let iconQueue = DispatchQueue(label: "com.vincent.geraldine.dock-window-icon", qos: .utility)
    private var lookupInFlight = false
    private var pendingPoint: CGPoint?
    private var hoverGeneration = UUID()
    private var contextMenuSuppression = DockPreviewContextMenuSuppression()
    private var contextMenuCheckInFlight = false
    private var displaySnapshot: DisplaySnapshot?
    private var dockProcessIdentifier: pid_t?
    private var dockApplicationItemFrames: [CGRect] = []
    private var applicationCandidates: [DockPreviewApplicationCandidate] = []
    private var windowSnapshots: [pid_t: [DockPreviewWindow]] = [:]
    private var windowSnapshotGenerations: [pid_t: UUID] = [:]
    private var screenRecordingAllowed = false

    private var isRunning: Bool { localMonitor != nil }

    func start() {
        guard !isRunning else { return }
        refreshDisplaySnapshot()
        refreshDockProcessIdentifier()
        refreshApplicationCandidates()
        screenRecordingAllowed = Permissions.hasScreenRecordingAccess()
        panel.prepare()
        if let dockProcessIdentifier {
            DockWindowPreviewAccessibility.warmHoverPath(dockProcessIdentifier: dockProcessIdentifier)
        }
        var events: NSEvent.EventTypeMask = [
            .leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .keyDown
        ]
        if !pointerTap.start() { events.insert(.mouseMoved) }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            self?.handle(event)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.handle(event)
            return event
        }
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.activeSpaceDidChangeNotification,
                     NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss() }
            })
        }
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            let isTermination = name == NSWorkspace.didTerminateApplicationNotification
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    if app?.bundleIdentifier == "com.apple.dock" { self.refreshDockProcessIdentifier() }
                    self.refreshApplicationCandidates()
                    if isTermination, let app, app.processIdentifier == self.presentation?.session.processIdentifier {
                        self.dismiss()
                    }
                }
            })
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshDisplaySnapshot()
                self?.dismiss()
            }
        }
        warmWindowSnapshots(for: applicationCandidates)
    }

    func updateScreenRecordingAccess(_ allowed: Bool) { screenRecordingAllowed = allowed }

    func stop() {
        pointerTap.stop()
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        globalMonitor = nil
        localMonitor = nil
        workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        workspaceObservers.removeAll()
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        contextMenuSuppression.reset()
        contextMenuCheckInFlight = false
        windowSnapshots.removeAll()
        windowSnapshotGenerations.removeAll()
        dockApplicationItemFrames.removeAll()
        dismiss()
        panel.stop()
    }

    private func handle(_ event: NSEvent) {
        switch event.type {
        case .mouseMoved:
            handlePointerMoved(to: NSEvent.mouseLocation)
        case .rightMouseDown:
            contextMenuSuppression.begin()
            dismiss()
        case .leftMouseDown:
            if !panel.contains(NSEvent.mouseLocation) { dismiss() }
        default:
            dismiss()
        }
    }

    private func handlePointerMoved(fromQuartz point: CGPoint) {
        guard let displaySnapshot else { return }
        handlePointerMoved(to: DockPreviewLayout.appKitPoint(fromQuartz: point,
                                                             primaryScreenMaxY: displaySnapshot.primaryScreenMaxY))
    }

    private func handlePointerMoved(to point: CGPoint) {
        if contextMenuSuppression.isActive {
            pendingPoint = point
            refreshContextMenuSuppression()
            return
        }
        guard NSEvent.pressedMouseButtons == 0 else { dismiss(); return }
        pointerMoved(to: point)
    }

    private func refreshContextMenuSuppression() {
        guard isRunning, contextMenuSuppression.isActive, !contextMenuCheckInFlight,
              let point = pendingPoint, let displaySnapshot, let dockProcessIdentifier else { return }
        let generation = hoverGeneration
        let quartzPoint = DockPreviewLayout.quartzPoint(fromAppKit: point, primaryScreenMaxY: displaySnapshot.primaryScreenMaxY)
        contextMenuCheckInFlight = true
        lookupQueue.async { [weak self] in
            let menuIsActive = DockWindowPreviewAccessibility.isDockContextMenuActive(
                at: quartzPoint, dockProcessIdentifier: dockProcessIdentifier
            )
            DispatchQueue.main.async {
                guard let self else { return }
                self.contextMenuCheckInFlight = false
                guard self.isRunning, generation == self.hoverGeneration,
                      self.contextMenuSuppression.allowsHover(afterCheckingDockMenu: menuIsActive),
                      let latestPoint = self.pendingPoint else { return }
                self.pendingPoint = nil
                self.pointerMoved(to: latestPoint)
            }
        }
    }

    private func pointerMoved(to point: CGPoint) {
        if let presentation, let panelFrame = panel.frame,
           DockPreviewLayout.keepsPreviewOpen(at: point, itemFrame: presentation.itemFrame,
                                              panelFrame: panelFrame, edge: presentation.edge) {
            hoverGeneration = UUID()
            pendingPoint = nil
            return
        }
        if let presentation,
           !DockPreviewLayout.isInDockItemBand(point, itemFrame: presentation.itemFrame, edge: presentation.edge) {
            dismissPresentation()
        }
        pendingPoint = point
        if presentation == nil, presentCachedPreview(at: point) { return }
        resolveHover()
    }

    private func presentCachedPreview(at point: CGPoint) -> Bool {
        guard let displaySnapshot, let dockProcessIdentifier else { return false }
        let quartzPoint = DockPreviewLayout.quartzPoint(fromAppKit: point, primaryScreenMaxY: displaySnapshot.primaryScreenMaxY)
        guard dockApplicationItemFrames.contains(where: { $0.contains(quartzPoint) }),
              let target = DockWindowPreviewAccessibility.target(
                  at: quartzPoint, dockProcessIdentifier: dockProcessIdentifier, candidates: applicationCandidates
              ), !target.app.isTerminated else { return false }
        let pid = target.app.processIdentifier
        let cachedWindows = windowSnapshots[pid] ?? []
        let windows = cachedWindows.isEmpty ? DockWindowPreviewAccessibility.visibleWindows(processIdentifier: pid) : cachedWindows
        guard !windows.isEmpty else { return false }
        if cachedWindows.isEmpty {
            windowSnapshots[pid] = windows
            windowSnapshotGenerations[pid] = UUID()
        }
        hoverGeneration = UUID()
        pendingPoint = nil
        present(target: target, windows: windows, refreshWindows: true)
        return true
    }

    private func resolveHover() {
        guard isRunning, !lookupInFlight, let point = pendingPoint,
              let displaySnapshot, let dockProcessIdentifier else { return }
        let generation = hoverGeneration
        let primaryScreenMaxY = displaySnapshot.primaryScreenMaxY
        let candidates = applicationCandidates
        let snapshots = windowSnapshots
        let quartzPoint = DockPreviewLayout.quartzPoint(fromAppKit: point, primaryScreenMaxY: primaryScreenMaxY)
        lookupInFlight = true
        lookupQueue.async { [weak self] in
            let target = DockWindowPreviewAccessibility.target(
                at: quartzPoint, dockProcessIdentifier: dockProcessIdentifier, candidates: candidates
            )
            let cached = target.flatMap { snapshots[$0.app.processIdentifier] } ?? []
            let immediate = !cached.isEmpty
                ? cached
                : (target.map { DockWindowPreviewAccessibility.visibleWindows(processIdentifier: $0.app.processIdentifier) } ?? [])
            let shouldRefresh = !immediate.isEmpty
            let windows = shouldRefresh ? immediate : (target.map { DockWindowPreviewAccessibility.windows(of: $0.app) } ?? [])
            DispatchQueue.main.async {
                guard let self else { return }
                self.lookupInFlight = false
                guard self.isRunning else { return }
                guard generation == self.hoverGeneration, let latestPoint = self.pendingPoint else {
                    self.resolveHover()
                    return
                }
                let latestQuartz = DockPreviewLayout.quartzPoint(fromAppKit: latestPoint, primaryScreenMaxY: primaryScreenMaxY)
                guard DockPreviewHoverMatching.accepts(queriedPoint: quartzPoint, currentPoint: latestQuartz,
                                                       targetFrame: target?.itemFrame) else {
                    self.resolveHover()
                    return
                }
                self.pendingPoint = nil
                guard let target, !target.app.isTerminated, !windows.isEmpty else {
                    self.dismissPresentation()
                    return
                }
                if !shouldRefresh {
                    self.windowSnapshots[target.app.processIdentifier] = windows
                    self.windowSnapshotGenerations[target.app.processIdentifier] = UUID()
                }
                self.present(target: target, windows: windows, refreshWindows: shouldRefresh)
            }
        }
    }

    private func present(target: DockPreviewTarget, windows: [DockPreviewWindow], refreshWindows: Bool = true) {
        guard let displaySnapshot else { return }
        let itemFrame = DockPreviewLayout.appKitFrame(fromQuartz: target.itemFrame,
                                                      primaryScreenMaxY: displaySnapshot.primaryScreenMaxY)
        guard let screen = displaySnapshot.screens.first(where: {
            $0.frame.contains(CGPoint(x: itemFrame.midX, y: itemFrame.midY))
        }) else { return }
        let edge = DockPreviewLayout.edge(for: itemFrame, in: screen.frame)
        let frame = DockPreviewLayout.panelFrame(itemFrame: itemFrame, edge: edge,
                                                 visibleFrame: screen.visibleFrame, windows: windows)
        let pid = target.app.processIdentifier
        let session = DockWindowPreviewSession(
            appName: target.app.localizedName ?? "Windows", appIcon: nil,
            processIdentifier: pid, windows: windows, screenRecordingAllowed: screenRecordingAllowed
        )
        captureTask?.cancel()
        captureTask = nil
        presentation = Presentation(itemFrame: itemFrame, quartzItemFrame: target.itemFrame, edge: edge, session: session)
        panel.show(session: session, frame: frame) { [weak self, weak session] id in
            guard let self, let session else { return }
            if session.select(id, activate: { DockWindowPreviewAccessibility.show($0, processIdentifier: pid) }) {
                self.dismiss()
            }
        }
        iconQueue.async { [weak self, weak session] in
            let icon = NSRunningApplication(processIdentifier: pid)?.icon
            DispatchQueue.main.async {
                if let self, let session, self.presentation?.session === session { session.appIcon = icon }
            }
        }
        DispatchQueue.main.async { [weak self, weak session] in
            guard let self, let session, self.presentation?.session === session else { return }
            self.captureTask = Task {
                await DockWindowPreviewCapture.loadThumbnails(for: session, scale: screen.backingScaleFactor,
                                                              viewportWidth: frame.width, contentRequest: nil)
            }
        }
        if refreshWindows { refreshWindowSnapshot(for: target) }
    }

    private func refreshDisplaySnapshot() {
        let screens = NSScreen.screens
        guard let primary = screens.first else { displaySnapshot = nil; return }
        displaySnapshot = DisplaySnapshot(
            primaryScreenMaxY: primary.frame.maxY,
            screens: screens.map { .init(frame: $0.frame, visibleFrame: $0.visibleFrame, backingScaleFactor: $0.backingScaleFactor) }
        )
    }

    private func refreshApplicationCandidates() {
        applicationCandidates = DockWindowPreviewAccessibility.applicationCandidates()
        let livePIDs = Set(applicationCandidates.map(\.processIdentifier))
        windowSnapshots = windowSnapshots.filter { livePIDs.contains($0.key) }
        windowSnapshotGenerations = windowSnapshotGenerations.filter { livePIDs.contains($0.key) }
        refreshDockApplicationItemFrames()
    }

    private func warmWindowSnapshots(for candidates: [DockPreviewApplicationCandidate]) {
        for candidate in candidates {
            guard let app = NSRunningApplication(processIdentifier: candidate.processIdentifier),
                  !app.isTerminated else { continue }
            let pid = app.processIdentifier
            let generation = UUID()
            windowSnapshotGenerations[pid] = generation
            windowSnapshotQueue.async { [weak self] in
                let windows = DockWindowPreviewAccessibility.windows(of: app)
                DispatchQueue.main.async {
                    guard let self, self.isRunning, !app.isTerminated, !windows.isEmpty,
                          self.windowSnapshotGenerations[pid] == generation else { return }
                    self.windowSnapshots[pid] = windows
                }
            }
        }
    }

    private func refreshWindowSnapshot(for target: DockPreviewTarget) {
        let pid = target.app.processIdentifier
        let generation = UUID()
        windowSnapshotGenerations[pid] = generation
        windowSnapshotQueue.async { [weak self] in
            let windows = DockWindowPreviewAccessibility.windows(of: target.app)
            DispatchQueue.main.async {
                guard let self, self.isRunning, !target.app.isTerminated,
                      self.windowSnapshotGenerations[pid] == generation else { return }
                let presentation = self.presentation
                let action = DockPreviewWindowRefreshPolicy.action(
                    refreshedProcessIdentifier: pid,
                    presentedProcessIdentifier: presentation?.session.processIdentifier,
                    windowsAreEmpty: windows.isEmpty,
                    snapshotsAreEquivalent: presentation.map {
                        DockPreviewWindowSnapshotMatching.equivalent($0.session.windows, windows)
                    } ?? false
                )
                self.windowSnapshots[pid] = windows.isEmpty ? nil : windows
                switch action {
                case .keepCurrentPresentation: return
                case .dismissCurrentPresentation: self.dismissPresentation()
                case .replaceCurrentPresentation:
                    guard let presentation else { return }
                    self.present(target: DockPreviewTarget(app: target.app, itemFrame: presentation.quartzItemFrame),
                                 windows: windows, refreshWindows: false)
                }
            }
        }
    }

    private func refreshDockProcessIdentifier() {
        dockProcessIdentifier = DockWindowPreviewAccessibility.dockProcessIdentifier()
        if let dockProcessIdentifier {
            DockWindowPreviewAccessibility.warmHoverPath(dockProcessIdentifier: dockProcessIdentifier)
        }
        refreshDockApplicationItemFrames()
    }

    private func refreshDockApplicationItemFrames() {
        dockApplicationItemFrames = dockProcessIdentifier.map(DockWindowPreviewAccessibility.applicationItemFrames) ?? []
    }

    private func dismissPresentation() {
        captureTask?.cancel()
        captureTask = nil
        panel.dismiss()
        presentation = nil
    }

    private func dismiss() {
        hoverGeneration = UUID()
        pendingPoint = nil
        dismissPresentation()
    }
}
