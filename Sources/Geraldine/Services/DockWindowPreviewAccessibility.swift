import AppKit
import ApplicationServices
import ScreenCaptureKit

struct DockPreviewTarget {
    let app: NSRunningApplication
    /// Quartz top-left-origin global coordinates.
    let itemFrame: CGRect
}

enum DockWindowPreviewAccessibility {
    static func dockProcessIdentifier() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.processIdentifier
    }

    static func warmHoverPath(dockProcessIdentifier: pid_t) {
        _ = AXTools.children(of: AXUIElementCreateApplication(dockProcessIdentifier))
        _ = WindowServerHitTest.onScreenWindows()
    }

    static func applicationCandidates() -> [DockPreviewApplicationCandidate] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated,
                  app.activationPolicy == .regular || app.bundleIdentifier == "com.apple.finder" else { return nil }
            return DockPreviewApplicationCandidate(
                processIdentifier: app.processIdentifier, bundleURL: app.bundleURL, name: app.localizedName ?? ""
            )
        }
    }

    static func applicationItemFrames(dockProcessIdentifier: pid_t) -> [CGRect] {
        var visited: [AXUIElement] = []
        return applicationItemFrames(in: AXUIElementCreateApplication(dockProcessIdentifier), visited: &visited)
    }

    private static func applicationItemFrames(in element: AXUIElement, visited: inout [AXUIElement]) -> [CGRect] {
        guard !visited.contains(where: { CFEqual($0, element) }) else { return [] }
        visited.append(element)
        var frames: [CGRect] = []
        if AXTools.string(element, kAXSubroleAttribute) == "AXApplicationDockItem",
           let frame = AXTools.frame(of: element), frame.width > 0, frame.height > 0 {
            frames.append(frame)
        }
        for child in AXTools.children(of: element) {
            frames += applicationItemFrames(in: child, visited: &visited)
        }
        return frames
    }

    static func isDockContextMenuActive(at point: CGPoint, dockProcessIdentifier: pid_t) -> Bool {
        if let hit = AXTools.element(at: point, inApplication: dockProcessIdentifier), hasMenuAncestor(hit) {
            return true
        }
        let dockElement = AXUIElementCreateApplication(dockProcessIdentifier)
        return AXTools.focusedElement(of: dockElement).map(hasMenuAncestor) ?? false
    }

    private static func hasMenuAncestor(_ element: AXUIElement) -> Bool {
        AXTools.firstAncestor(of: element) {
            let role = AXTools.string($0, kAXRoleAttribute)
            return role == kAXMenuRole || role == kAXMenuItemRole
        } != nil
    }

    /// `candidates` is evaluated only once `point` hits an `AXApplicationDockItem`.
    static func target(
        at point: CGPoint, dockProcessIdentifier: pid_t,
        candidates: @autoclosure () -> [DockPreviewApplicationCandidate],
        messagingTimeout: Float? = nil
    ) -> DockPreviewTarget? {
        guard let element = AXTools.element(at: point, inApplication: dockProcessIdentifier,
                                            messagingTimeout: messagingTimeout) else { return nil }
        var hitPID: pid_t = 0
        guard AXUIElementGetPid(element, &hitPID) == .success, hitPID == dockProcessIdentifier else { return nil }
        guard let item = AXTools.firstAncestor(of: element, messagingTimeout: messagingTimeout, matching: {
            AXTools.string($0, kAXSubroleAttribute) == "AXApplicationDockItem"
        }) else { return nil }
        return target(for: item, candidates: candidates())
    }

    private static func target(for item: AXUIElement,
                               candidates: [DockPreviewApplicationCandidate]) -> DockPreviewTarget? {
        guard let frame = AXTools.frame(of: item), frame.width > 0, frame.height > 0 else { return nil }
        let title = AXTools.string(item, kAXTitleAttribute) ?? AXTools.string(item, kAXDescriptionAttribute) ?? ""
        guard let pid = DockPreviewApplicationMatching.processIdentifier(
            itemURL: AXTools.fileURL(of: item), title: title, candidates: candidates
        ), let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return nil }
        return DockPreviewTarget(app: app, itemFrame: frame)
    }

    static func windows(of app: NSRunningApplication) -> [DockPreviewWindow] {
        var windows: [DockPreviewWindow] = []
        for element in AXTools.windows(of: app) {
            guard AXTools.string(element, kAXRoleAttribute) == kAXWindowRole,
                  !windows.contains(where: { CFEqual($0.element, element) }) else { continue }
            windows.append(DockPreviewWindow(
                element: element,
                title: (AXTools.string(element, kAXTitleAttribute) ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
                frame: AXTools.frame(of: element),
                isMinimized: AXTools.isMinimized(element)
            ))
        }
        return windows.isEmpty ? visibleWindows(processIdentifier: app.processIdentifier) : windows
    }

    static func visibleWindows(processIdentifier: pid_t) -> [DockPreviewWindow] {
        var seen = Set<CGWindowID>()
        return WindowServerHitTest.onScreenWindows().compactMap { entry in
            guard (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == processIdentifier,
                  (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let number = entry[kCGWindowNumber as String] as? NSNumber,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 0, bounds.height > 0 else { return nil }
            let windowID = number.uint32Value
            guard seen.insert(windowID).inserted else { return nil }
            let title = (entry[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isOnscreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1
            return DockPreviewWindow(windowID: windowID, processIdentifier: processIdentifier,
                                     title: title, frame: bounds, isMinimized: !isOnscreen && alpha == 0)
        }
    }

    @MainActor
    static func show(_ window: DockPreviewWindow, processIdentifier: pid_t) -> Bool {
        guard Permissions.hasAccessibilityAccess(),
              let app = NSRunningApplication(processIdentifier: processIdentifier), !app.isTerminated,
              let element = resolvedElement(for: window, app: app) else { return false }
        let resolvedWindow = window.resolving(element: element)
        if AXTools.isMinimized(element), !AXTools.setBool(false, kAXMinimizedAttribute, on: element) {
            return false
        }
        AXTools.setBool(true, kAXMainAttribute, on: element)
        guard AXTools.perform(element, kAXRaiseAction) else { return false }
        let activated = WindowActionService.activate(app, selecting: resolvedWindow)
        AXTools.perform(element, kAXRaiseAction)
        return activated
    }

    private static func resolvedElement(for window: DockPreviewWindow, app: NSRunningApplication) -> AXUIElement? {
        let windows = AXTools.windows(of: app)
        guard let windowID = window.windowID else {
            return windows.first { CFEqual($0, window.element) }
        }
        if let resolved = windows.first(where: { AXTools.windowID(of: $0) == windowID }) { return resolved }
        guard let frame = window.frame else { return nil }
        for point in DockPreviewSelectionMatching.hitTestPoints(in: frame) {
            guard let hit = AXTools.element(at: point, inApplication: app.processIdentifier),
                  let candidate = AXTools.window(containing: hit),
                  AXTools.windowID(of: candidate) == windowID else { continue }
            return candidate
        }
        return nil
    }
}

struct DockPreviewCaptureSource: @unchecked Sendable {
    let window: SCWindow
    let candidate: DockPreviewCaptureCandidate
}

typealias DockPreviewContentRequest = Task<[DockPreviewCaptureSource], Error>

@MainActor
enum DockPreviewCaptureScheduling {
    static func load(windows: [DockPreviewWindow], initiallyVisible: Set<UUID>,
                     capture: @escaping @MainActor (DockPreviewWindow) async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            for window in windows where initiallyVisible.contains(window.id) {
                guard !Task.isCancelled else { break }
                group.addTask { @MainActor in
                    guard !Task.isCancelled else { return }
                    await capture(window)
                }
            }
        }
        for window in windows where !initiallyVisible.contains(window.id) {
            guard !Task.isCancelled else { return }
            await capture(window)
        }
    }
}

@MainActor
enum DockWindowPreviewCapture {
    nonisolated static func prepare(processIdentifier: pid_t) -> DockPreviewContentRequest {
        Task(priority: .userInitiated) {
            try Task.checkCancellation()
            guard Permissions.hasScreenRecordingAccess() else { return [] }
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            try Task.checkCancellation()
            return content.windows.compactMap { window in
                guard window.owningApplication?.processID == processIdentifier, window.windowLayer == 0 else { return nil }
                return DockPreviewCaptureSource(window: window, candidate: DockPreviewCaptureCandidate(
                    windowID: window.windowID, processIdentifier: processIdentifier,
                    title: (window.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines), frame: window.frame
                ))
            }
        }
    }

    static func loadThumbnails(for session: DockWindowPreviewSession, scale: CGFloat,
                               viewportWidth: CGFloat, contentRequest: DockPreviewContentRequest?) async {
        guard !Task.isCancelled else { contentRequest?.cancel(); return }
        guard session.screenRecordingAllowed else {
            contentRequest?.cancel()
            markUnavailable(session)
            return
        }
        let request = contentRequest ?? prepare(processIdentifier: session.processIdentifier)
        defer { request.cancel() }
        do {
            let sources = try await withTaskCancellationHandler { try await request.value } onCancel: { request.cancel() }
            guard !Task.isCancelled else { return }
            let candidates = sources.map(\.candidate)
            await DockPreviewCaptureScheduling.load(
                windows: session.windows,
                initiallyVisible: DockPreviewLayout.initiallyVisibleWindowIDs(windows: session.windows, viewportWidth: viewportWidth)
            ) { window in
                guard !Task.isCancelled else { return }
                guard let windowID = DockPreviewCaptureMatching.windowID(
                    for: window, processIdentifier: session.processIdentifier,
                    windows: session.windows, candidates: candidates
                ), let source = sources.first(where: { $0.candidate.windowID == windowID }),
                   source.candidate.frame.width > 0, source.candidate.frame.height > 0 else {
                    session.thumbnails[window.id] = .unavailable
                    return
                }
                do {
                    let image = try await captureImage(source: source, scale: scale)
                    if !Task.isCancelled { session.thumbnails[window.id] = .image(NSImage(cgImage: image, size: .zero)) }
                } catch {
                    if !Task.isCancelled { session.thumbnails[window.id] = .unavailable }
                }
            }
        } catch {
            if !Task.isCancelled { markUnavailable(session) }
        }
    }

    private static func markUnavailable(_ session: DockWindowPreviewSession) {
        for window in session.windows { session.thumbnails[window.id] = .unavailable }
    }

    private static func captureImage(source: DockPreviewCaptureSource, scale: CGFloat) async throws -> CGImage {
        try Task.checkCancellation()
        let frame = source.candidate.frame
        let imageScale = min(DockPreviewLayout.thumbnailSize.width * scale / frame.width,
                             DockPreviewLayout.thumbnailSize.height * scale / frame.height)
        let width = max(1, Int(frame.width * imageScale))
        let height = max(1, Int(frame.height * imageScale))
        let filter = SCContentFilter(desktopIndependentWindow: source.window)
        if #available(macOS 26.0, *) {
            let config = SCScreenshotConfiguration()
            config.width = width
            config.height = height
            config.showsCursor = false
            config.ignoreShadows = true
            config.dynamicRange = .sdr
            let output = try await SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config)
            guard let image = output.sdrImage else { throw CaptureError.missingImage }
            return image
        }
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.showsCursor = false
        config.capturesAudio = false
        config.ignoreShadowsSingleWindow = true
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    private enum CaptureError: Error { case missingImage }
}
