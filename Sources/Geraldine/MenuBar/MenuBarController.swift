import AppKit
import Combine
import QuartzCore
import SwiftUI

/// The status item splits and reduces history exactly like the popover charts, so
/// a restart or collection gap never draws a line the monitor did not measure.
typealias MenuBarTimelineRendering = TimelineChartRendering

enum MenuBarStatusAnimationPolicy {
    static func shouldShimmer(sameKind: Bool, oldNumber: String, newNumber: String,
                              hasAnimationValues: Bool) -> Bool {
        sameKind &&
        !oldNumber.isEmpty &&
        oldNumber == newNumber &&
        hasAnimationValues
    }

    /// GPU and thermal samples land a few dozen milliseconds after the
    /// 1 Hz monitor tick. Retargeting an in-flight roll/crossfade/shimmer
    /// onto those sparkline-only updates keeps the status-item display
    /// link compositing at full frame rate.
    static func shouldRetargetInFlight(
        animationInFlight: Bool,
        sameKind: Bool,
        sameSource: Bool,
        oldNumber: String,
        newNumber: String
    ) -> Bool {
        guard animationInFlight else { return false }
        return !sameKind || !sameSource || oldNumber != newNumber
    }

    static func shouldStartAnimation(elapsedSinceLast: TimeInterval,
                                     minimumInterval: TimeInterval) -> Bool {
        elapsedSinceLast >= minimumInterval
    }
}

enum MenuBarPanelPlacement {
    static let preferredWidth: CGFloat = 640
    static let edgeInset: CGFloat = 10
    static let minimumHeight: CGFloat = 360
    static let initialHeight: CGFloat = 700

    static func frame(in visibleFrame: NSRect, contentHeight: CGFloat) -> NSRect {
        let width = min(preferredWidth, max(1, visibleFrame.width - edgeInset * 2))
        let maximumHeight = max(1, visibleFrame.height - edgeInset * 2)
        let height = min(max(contentHeight, minimumHeight), maximumHeight)
        return NSRect(
            x: visibleFrame.maxX - width - edgeInset,
            y: visibleFrame.maxY - height - edgeInset,
            width: width,
            height: height
        )
    }
}

private final class MenuBarPanel: NSPanel {
    var dismissAction: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        dismissAction?()
    }
}

@MainActor
final class MenuBarController: NSObject, NSWindowDelegate {
    private let state: AppState
    private var statusItem: NSStatusItem?
    /// Monitor, layout, and appearance subscriptions that live and die with the item.
    private var statusSinks = Set<AnyCancellable>()
    private var cancellables = Set<AnyCancellable>()
    private var currentStatusPlan: StatusPlan?
    private let renderer = StatusImageRenderer()
    private var statusRenderCache = StatusRenderCache()
    private var statusRenderPending = false
    /// Cached because the workspace query is not free and the display link would
    /// otherwise ask it on every vblank. Refreshed by the accessibility notification.
    private var reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    private var appliedAccessibilityValue: String?

    private let statusItemHorizontalPadding: CGFloat = 8
    private let statusAnimationDuration: TimeInterval = 0.24
    private let statusCrossfadeDuration: TimeInterval = 0.14
    private let statusShimmerDuration: TimeInterval = 0.5
    /// Shimmer is a freshness cue, not a metronome: without a cooldown it fires
    /// on every unchanged sample (~1/s), keeping the display link compositing
    /// images half of every second forever.
    private let statusShimmerCooldown: TimeInterval = 10
    /// Digit rolls at the 1 Hz monitor cadence keep WindowServer compositing
    /// the status item. Space them so a noisy CPU readout cannot retrigger
    /// a 60 fps display link every sample.
    private let statusAnimationMinInterval: TimeInterval = 0.8
    private var lastShimmerStart: CFTimeInterval = -.infinity
    private var lastStatusAnimationAt: CFTimeInterval = -.infinity

    /// The in-flight roll, crossfade, or shimmer. It is paced by a persistent, paused
    /// CADisplayLink so frames land on real vblanks (no Timer-vs-vsync beat, no
    /// per-frame main-actor hop). Everything that doesn't move during an animation —
    /// geometry, the split numbers, and the static base image — is rendered once
    /// when it starts and reused every frame.
    private struct StatusAnimation {
        enum Mode {
            case digits(base: CGImage, oldNumber: String, newNumber: String,
                        oldColor: NSColor, direction: CGFloat)
            case crossfade(from: NSImage, to: NSImage)
            /// `base` is the finished target image; `highlight` is its number pre-drawn
            /// in the sweep color, so a frame is compositing, never text layout.
            case shimmer(base: NSImage, highlight: CGImage)
        }

        var mode: Mode
        var target: StatusPlan
        var geometry: StatusGeometry
        var duration: TimeInterval
        var start = CACurrentMediaTime()
        /// Quantized progress of the frame on screen. A vblank that would paint the
        /// same pixels skips composing and never re-sends `button.image`.
        var lastFrameKey: Int?

        var isShimmer: Bool {
            if case .shimmer = mode { return true }
            return false
        }

        /// The already-drawn image of `target`, when the mode rendered one.
        var targetImage: NSImage? {
            switch mode {
            case .digits: return nil
            case .crossfade(_, let image), .shimmer(let image, _): return image
            }
        }
    }

    private var statusDisplayLink: CADisplayLink?
    private var animation: StatusAnimation?

    private var panelContentHeight = MenuBarPanelPlacement.initialHeight

    private lazy var panel: MenuBarPanel = {
        let frame = NSRect(
            x: 0,
            y: 0,
            width: MenuBarPanelPlacement.preferredWidth,
            height: MenuBarPanelPlacement.initialHeight
        )
        let panel = MenuBarPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovable = false
        panel.isMovableByWindowBackground = false
        panel.animationBehavior = .utilityWindow
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.delegate = self
        panel.dismissAction = { [weak self] in self?.hidePanel() }
        panel.contentViewController = NSHostingController(
            rootView: MenuBarView(onContentHeightChange: { [weak self] height in
                self?.panelContentHeightDidChange(height)
            })
                .environmentObject(state)
                .environmentObject(state.monitor)
                .environmentObject(state.network)
                .environmentObject(state.devices)
                .environmentObject(state.layout)
                .environmentObject(state.keepAwake)
                .environmentObject(state.calendar)
                .environmentObject(state.aiUsage)
                .environmentObject(state.updates)
        )
        return panel
    }()

    init(state: AppState) {
        self.state = state
        super.init()
        observeState()
        syncVisibility()
    }

    private func observeState() {
        state.$appShape
            .sink { [weak self] _ in
                Task { @MainActor in self?.syncVisibility() }
            }
            .store(in: &cancellables)

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    self.reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    self.redrawStatusItem()
                }
            }
            .store(in: &cancellables)

        // Share the monitor's reconciled startup and sleep/wake state. A second
        // notification-only flag would miss sleep before this controller exists.
        state.monitor.$displaysAsleep
            .dropFirst()
            // Published delivers in willSet; render after the state commits.
            .sink { [weak self] _ in
                Task { @MainActor in self?.redrawStatusItem() }
            }
            .store(in: &cancellables)
    }

    private func syncVisibility() {
        if state.appShape.showsMenuBar {
            ensureStatusItem()
        } else {
            hidePanel()
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
                statusSinks.removeAll()
                // Break the link's strong reference to this controller.
                statusDisplayLink?.invalidate()
                statusDisplayLink = nil
                invalidateStatusRendering()
            }
        }
    }

    private func ensureStatusItem() {
        guard statusItem == nil else { return }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.isVisible = true
        statusItem = item
        invalidateStatusRendering()
        guard let button = item.button else { return }

        button.target = self
        button.action = #selector(togglePanel(_:))
        button.toolTip = "Geraldine"
        button.imageScaling = .scaleNone
        button.imagePosition = .imageOnly
        button.setAccessibilityLabel("Geraldine status")
        button.setAccessibilityHelp("Open Geraldine")
        appliedAccessibilityValue = nil

        // Key on the light/dark choice only: macOS 27.2 re-sends the raw appearance
        // eight times per image assignment (see StatusAppearanceChanges).
        StatusAppearanceChanges.distinct(
            button.publisher(for: \.effectiveAppearance, options: [.initial, .new])
        )
        .sink { [weak self] _ in
            Task { @MainActor in self?.redrawStatusItem() }
        }
        .store(in: &statusSinks)

        renderStatusItem()

        #if DEBUG
        runShimmerProbeIfRequested()

        if CommandLine.arguments.contains("--show-menu-panel") {
            DispatchQueue.main.async { [weak self, weak button] in
                guard let self, let button else { return }
                self.showPanel(from: button)
            }
        }
        #endif

        // Render once after each monitor refresh. objectWillChange fires before every
        // published assignment, and GPU/thermal samples hop back onto the main
        // actor a moment later — debounce folds that burst into one draw.
        state.monitor.objectWillChange
            .debounce(for: .milliseconds(80), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.scheduleStatusRender() }
            .store(in: &statusSinks)
        state.layout.objectWillChange
            .sink { [weak self] _ in self?.scheduleStatusRender() }
            .store(in: &statusSinks)
    }

    private func scheduleStatusRender() {
        guard !statusRenderPending else { return }
        statusRenderPending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.statusRenderPending = false
            self.renderStatusItem()
        }
    }

    /// Appearance, accessibility, and sleep/wake changes repaint from scratch.
    private func redrawStatusItem() {
        invalidateStatusRendering()
        renderStatusItem()
    }

    #if DEBUG
    /// `--shimmer-probe <dir>`: render the shimmer compositor mid-sweep and
    /// write base/shimmer PNGs for byte-level comparison, bypassing timing,
    /// occlusion, and screen capture entirely.
    private func runShimmerProbeIfRequested() {
        guard let probeIndex = CommandLine.arguments.firstIndex(of: "--shimmer-probe"),
              probeIndex + 1 < CommandLine.arguments.count else { return }
        let dir = CommandLine.arguments[probeIndex + 1]
        let probePlan = plan()
        let geometry = renderer.geometry(for: probePlan)
        let base = renderer.image(for: probePlan)
        let highlight = renderer.shimmerHighlight(for: probePlan, geometry: geometry)
        let mid = highlight.map {
            renderer.shimmerFrame(base: base, highlight: $0, geometry: geometry, progress: 0.5)
        } ?? base
        for (name, image) in [("base", base), ("shimmer", mid)] {
            guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:])
            else { continue }
            try? png.write(to: URL(fileURLWithPath: "\(dir)/shimmer-probe-\(name).png"))
        }
    }
    #endif

    @objc private func togglePanel(_ sender: NSStatusBarButton) {
        if panel.isVisible {
            hidePanel()
        } else {
            showPanel(from: sender)
        }
    }

    private func showPanel(from sender: NSStatusBarButton) {
        // Refresh the on-demand panels right before the menu-bar surface appears.
        state.network.refreshWiFi()
        state.devices.refresh()
        state.setMenuBarPopoverVisible(true)
        positionPanel(on: sender.window?.screen ?? NSScreen.main)
        sender.highlight(true)
        panel.makeKeyAndOrderFront(nil)
        if !panel.isVisible { hidePanel() }
    }

    private func positionPanel(on screen: NSScreen?) {
        guard let visibleFrame = screen?.visibleFrame ?? NSScreen.main?.visibleFrame else { return }
        panel.setFrame(
            MenuBarPanelPlacement.frame(in: visibleFrame, contentHeight: panelContentHeight),
            display: true
        )
    }

    private func panelContentHeightDidChange(_ height: CGFloat) {
        guard height.isFinite, height > 0 else { return }
        panelContentHeight = height
        guard panel.isVisible else { return }
        positionPanel(on: panel.screen ?? statusItem?.button?.window?.screen)
    }

    private func hidePanel() {
        guard panel.isVisible || state.menuBarPopoverVisible else { return }
        panel.orderOut(nil)
        state.setMenuBarPopoverVisible(false)
        statusItem?.button?.highlight(false)
    }

    func windowDidResignKey(_ notification: Notification) {
        guard notification.object as? NSWindow === panel, panel.isVisible else { return }
        // A click on the status item resigns the panel before AppKit delivers the
        // button action. Defer one turn so togglePanel can close it instead of seeing
        // an already-hidden panel and immediately reopening it. Ordinary outside
        // clicks still dismiss once their event finishes.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.panel.isVisible, !self.panel.isKeyWindow else { return }
            self.hidePanel()
        }
    }

    // MARK: - Status item rendering
    //
    // The live readout is drawn into an image (rather than hosting a SwiftUI view
    // directly inside the status button). Drawing an image is the robust, standard
    // approach used by menu-bar monitors — it sizes and displays reliably, where a
    // hosted custom view can fail to be adopted into the menu bar.

    private func renderStatusItem() {
        guard !state.monitor.displaysAsleep, let button = statusItem?.button else { return }
        // Follow the menu bar across displays: a new backing scale repaints crisply.
        let scale = button.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        if renderer.scale != scale {
            renderer.scale = scale
            statusRenderCache.invalidate()
        }
        let nextPlan = plan()
        let signature = nextPlan.signature
        // Monitor publishes several times per second (CPU, memory, network, GPU,
        // thermal). When only a hidden metric moved, the image already on screen
        // is pixel-identical; redrawing it would just wake WindowServer.
        if animation == nil,
           statusRenderCache.canReuse(signature, hasImage: button.image != nil) { return }
        statusRenderCache.invalidate()
        defer {
            if animation == nil { statusRenderCache.record(signature) }
            self.currentStatusPlan = nextPlan
        }
        // Drawn lazily: the digit-roll and shimmer branches render their own
        // frames, so an eager draw here would be thrown away on those paths.
        var cachedNextImage: NSImage?
        func nextImage() -> NSImage {
            if let cachedNextImage { return cachedNextImage }
            let image = renderer.image(for: nextPlan)
            cachedNextImage = image
            return image
        }
        let accessibilityValue = self.accessibilityValue(for: nextPlan)
        if accessibilityValue != appliedAccessibilityValue {
            button.setAccessibilityValue(accessibilityValue)
            appliedAccessibilityValue = accessibilityValue
        }

        guard !reduceMotion,
              let currentStatusPlan,
              currentStatusPlan.sourceID == nextPlan.sourceID else {
            stopStatusAnimation()
            applyStatusImage(nextImage(), to: button)
            return
        }
        func crossfade() {
            animateStatusCrossfade(button: button,
                                   from: button.image ?? renderer.image(for: currentStatusPlan),
                                   to: nextImage(), targetPlan: nextPlan)
        }

        // A decorative shimmer must never occupy the animation slot a real value
        // change needs: renders arrive ~2x per second, so an in-flight shimmer
        // would otherwise demote every digit change to the retarget crossfade
        // below and the digit roll would never be seen.
        if animation?.isShimmer == true { stopStatusAnimation() }

        let oldParts = currentStatusPlan.parts
        let newParts = nextPlan.parts
        let sameKind = currentStatusPlan.kind == nextPlan.kind
        // A new sample can arrive before a digit roll finishes. Retarget from the
        // image currently on screen so the number never snaps back to the last
        // completed plan — but only when the displayed identity actually
        // changed. Sparkline-only ticks must not restart the display link.
        if animation != nil {
            if MenuBarStatusAnimationPolicy.shouldRetargetInFlight(
                animationInFlight: true,
                sameKind: sameKind,
                sameSource: currentStatusPlan.sourceID == nextPlan.sourceID,
                oldNumber: oldParts.number,
                newNumber: newParts.number
            ) {
                crossfade()
            }
            return
        }

        // Rolling old digits over a newly colored chart creates a brief false state
        // at threshold crossings. A whole-image crossfade keeps each rendered frame's
        // readout and chart together instead.
        if sameKind,
           oldParts.prefix != newParts.prefix || oldParts.suffix != newParts.suffix
            || Self.colorsDiffer(currentStatusPlan.color, nextPlan.color) {
            crossfade()
            return
        }

        let hasAnimationValues = currentStatusPlan.animationValue != nil && nextPlan.animationValue != nil
        if sameKind, hasAnimationValues,
           !oldParts.number.isEmpty, !newParts.number.isEmpty,
           StatusLabelParts.hasDigitChange(from: oldParts.number, to: newParts.number),
           MenuBarStatusAnimationPolicy.shouldStartAnimation(
            elapsedSinceLast: CACurrentMediaTime() - lastStatusAnimationAt,
            minimumInterval: statusAnimationMinInterval
           ) {
            lastStatusAnimationAt = CACurrentMediaTime()
            animateStatusRoll(button: button, from: currentStatusPlan, to: nextPlan)
            return
        }

        if MenuBarStatusAnimationPolicy.shouldShimmer(
            sameKind: sameKind,
            oldNumber: oldParts.number,
            newNumber: newParts.number,
            hasAnimationValues: hasAnimationValues
        ), CACurrentMediaTime() - lastShimmerStart >= statusShimmerCooldown {
            animateStatusShimmer(button: button, to: nextPlan)
            return
        }

        if !sameKind {
            crossfade()
            return
        }

        stopStatusAnimation()
        applyStatusImage(nextImage(), to: button)
    }

    private static func colorsDiffer(_ old: NSColor, _ new: NSColor) -> Bool {
        guard let old = old.usingColorSpace(.sRGB), let new = new.usingColorSpace(.sRGB) else {
            return !old.isEqual(new)
        }
        let tolerance: CGFloat = 0.001
        return abs(old.redComponent - new.redComponent) > tolerance
            || abs(old.greenComponent - new.greenComponent) > tolerance
            || abs(old.blueComponent - new.blueComponent) > tolerance
            || abs(old.alphaComponent - new.alphaComponent) > tolerance
    }

    private func applyStatusImage(_ image: NSImage, to button: NSStatusBarButton) {
        setStatusLength(for: image.size.width)
        guard button.image !== image else { return }
        button.image = image
    }

    /// Adopt the target width immediately; only pixels animate. The status item
    /// never interpolates its width or perturbs neighboring menu-bar items.
    private func setStatusLength(for imageWidth: CGFloat) {
        let width = max(24, ceil(imageWidth + statusItemHorizontalPadding))
        if statusItem?.length != width { statusItem?.length = width }
    }

    private func animateStatusRoll(button: NSStatusBarButton, from oldPlan: StatusPlan, to newPlan: StatusPlan) {
        let geometry = renderer.geometry(for: newPlan, comparing: oldPlan)
        guard let base = renderer.baseLayer(for: newPlan, geometry: geometry) else {
            applyStatusImage(renderer.image(for: newPlan), to: button)
            return
        }
        let direction: CGFloat
        switch (oldPlan.animationValue, newPlan.animationValue) {
        case let (old?, new?) where new > old: direction = -1
        case let (old?, new?) where new < old: direction = 1
        default: direction = 0
        }
        startAnimation(StatusAnimation(
            mode: .digits(base: base, oldNumber: oldPlan.parts.number, newNumber: newPlan.parts.number,
                          oldColor: oldPlan.color, direction: direction),
            target: newPlan, geometry: geometry, duration: statusAnimationDuration
        ), button: button)
    }

    private func animateStatusCrossfade(button: NSStatusBarButton, from oldImage: NSImage,
                                        to newImage: NSImage, targetPlan: StatusPlan) {
        startAnimation(StatusAnimation(
            mode: .crossfade(from: oldImage, to: newImage),
            target: targetPlan, geometry: renderer.geometry(for: targetPlan),
            duration: statusCrossfadeDuration
        ), button: button)
    }

    private func animateStatusShimmer(button: NSStatusBarButton, to newPlan: StatusPlan) {
        // Shimmer runs only over an unchanged number, so the target's own geometry
        // matches the one that drew the image already on screen.
        let geometry = renderer.geometry(for: newPlan)
        let base = renderer.image(for: newPlan)
        guard let highlight = renderer.shimmerHighlight(for: newPlan, geometry: geometry) else {
            stopStatusAnimation()
            applyStatusImage(base, to: button)
            return
        }
        let shimmer = StatusAnimation(mode: .shimmer(base: base, highlight: highlight),
                                      target: newPlan, geometry: geometry,
                                      duration: statusShimmerDuration)
        lastShimmerStart = shimmer.start
        startAnimation(shimmer, button: button)
    }

    private func startAnimation(_ next: StatusAnimation, button: NSStatusBarButton) {
        animation = next
        setStatusLength(for: next.geometry.size.width)
        ensureStatusDisplayLink(for: button)
        statusDisplayLink?.isPaused = false
    }

    /// A persistent, paused display link tied to the status button (an NSView). Created
    /// lazily, runs only while an animation is in flight, and is invalidated when the
    /// status item goes away (see syncVisibility) to break the link's strong ref to its target.
    private func ensureStatusDisplayLink(for button: NSStatusBarButton) {
        guard statusDisplayLink == nil else { return }
        let link = button.displayLink(target: self, selector: #selector(stepStatusAnimation(_:)))
        // No preferredFrameRateRange: constraining it to 15-30 on this fixed
        // 60Hz display stopped the link from firing at all, silently killing
        // rolls and shimmers. Animations are short and cadence-gated, so
        // full-rate frames are cheap.
        link.add(to: .main, forMode: .common)
        link.isPaused = true
        statusDisplayLink = link
    }

    @MainActor @objc private func stepStatusAnimation(_ link: CADisplayLink) {
        guard let button = statusItem?.button, var current = animation else {
            link.isPaused = true
            return
        }
        let progress = min(1, (CACurrentMediaTime() - current.start) / max(current.duration, 0.001))
        // Complete before composing an intermediate image. Reduce Motion can
        // change during a roll, and the latest plan may include newer chart data.
        if progress >= 1 || reduceMotion {
            link.isPaused = true
            let finalPlan = currentStatusPlan ?? current.target
            let finalSignature = finalPlan.signature
            let finalImage = finalSignature == current.target.signature
                ? (current.targetImage ?? renderer.image(for: finalPlan))
                : renderer.image(for: finalPlan)
            animation = nil
            applyStatusImage(finalImage, to: button)
            statusRenderCache.record(finalSignature)
            return
        }

        let eased = smoothStep(CGFloat(progress))
        // 1/512 of the eased curve is below 8-bit alpha and far below a pixel of travel.
        let frameKey = Int((current.isShimmer ? CGFloat(progress) : eased) * 512)
        guard frameKey != current.lastFrameKey else { return }
        current.lastFrameKey = frameKey
        animation = current

        let frame: NSImage
        switch current.mode {
        case let .digits(base, oldNumber, newNumber, oldColor, direction):
            let travel = direction == 0 ? 0 : min(current.geometry.height * 0.62, 10) * direction
            frame = renderer.rollFrame(base: base, geometry: current.geometry,
                                       from: oldNumber, to: newNumber,
                                       oldColor: oldColor, newColor: current.target.color,
                                       progress: eased, travel: travel)
        case let .crossfade(from, to):
            frame = renderer.crossfadeFrame(from: from, to: to, progress: eased)
        case let .shimmer(base, highlight):
            frame = renderer.shimmerFrame(base: base, highlight: highlight,
                                          geometry: current.geometry, progress: CGFloat(progress))
        }
        applyStatusImage(frame, to: button)
    }

    private func smoothStep(_ value: CGFloat) -> CGFloat {
        let x = min(1, max(0, value))
        return x * x * (3 - 2 * x)
    }

    private func stopStatusAnimation() {
        statusDisplayLink?.isPaused = true
        animation = nil
    }

    private func invalidateStatusRendering() {
        stopStatusAnimation()
        currentStatusPlan = nil
        statusRenderCache.invalidate()
        renderer.invalidateResolvedColors()
    }

    // MARK: Plans

    private func plan() -> StatusPlan {
        var result = metricPlan()
        // One shared refresh already supplies the visible sampling cadence.
        // Anchor the cached chart to that frame, so duplicate async publishes
        // can reuse it while retained history still advances on every tick.
        result.timelineEnd = state.monitor.lastRefreshAt?.timeIntervalSinceReferenceDate
            ?? Date().timeIntervalSinceReferenceDate
        return result
    }

    private static let thermalUnavailableWaveform: [Double] = [0.38, 0.48, 0.42, 0.62, 0.34, 0.58, 0.46, 0.54]
    private static let menuBarSparklineLimit = 60
    private static let menuBarMetricWindow: TimeInterval = 60
    private static let networkAreaGradient: MetricGradientSpec = {
        let color = NSColor(Theme.Chart.blue)
        return MetricGradientSpec(stops: [
            .init(color: Color(nsColor: color.withAlphaComponent(0.24)), location: 0),
            .init(color: Color(nsColor: color.withAlphaComponent(0.03)), location: 1)
        ])
    }()

    private static func samples(_ history: [MetricSample]) -> [StatusRenderSignature.Sample] {
        history.map { StatusRenderSignature.Sample(timestamp: $0.timestamp, value: $0.value, sessionID: $0.sessionID) }
    }

    /// The compact 60-second sparkline the CPU and memory readouts share.
    private func usagePlan(_ kind: MetricKind, history: [MetricSample], fraction: Double) -> StatusPlan {
        StatusPlan(kind: kind,
                   samples: Self.samples(history),
                   timelineDuration: Self.menuBarMetricWindow,
                   timelineMaximumCount: Self.menuBarSparklineLimit,
                   label: Fmt.percent(fraction), widthSample: "100%",
                   color: NSColor(MetricPresentationPolicy.usageReadoutColor(fraction)),
                   animationValue: fraction * 100,
                   gradient: MetricChartStyle.gradient(for: kind),
                   domain: MetricChartStyle.normalizedDomain,
                   sampleColor: { NSColor(MetricPresentationPolicy.usageChartColor($0)) })
    }

    private func metricPlan() -> StatusPlan {
        let m = state.monitor
        switch state.layout.menuBarKind(hasBattery: m.hasBattery) {
        case .temperature:
            guard m.thermal.available else {
                let retained = Self.samples(m.thermalHistory)
                return StatusPlan(kind: .temperature,
                                  samples: retained.isEmpty ? nil : retained,
                                  fallbackSeries: retained.isEmpty ? Self.thermalUnavailableWaveform : nil,
                                  timelineDuration: Self.menuBarMetricWindow,
                                  timelineMaximumCount: Self.menuBarSparklineLimit,
                                  label: "N/A", widthSample: "888°",
                                  color: .secondaryLabelColor,
                                  animationValue: nil,
                                  gradient: retained.isEmpty ? nil : Thermal.gradient,
                                  domain: retained.isEmpty ? 0...1 : Thermal.chartDomain,
                                  showsLatestEndpoint: false)
            }
            return StatusPlan(kind: .temperature,
                              samples: Self.samples(m.thermalHistory),
                              timelineDuration: Self.menuBarMetricWindow,
                              timelineMaximumCount: Self.menuBarSparklineLimit,
                              label: "\(Int(m.thermal.cpu.rounded()))°", widthSample: "888°",
                              color: NSColor(Thermal.readoutColor(m.thermal.cpu)),
                              animationValue: m.thermal.cpu,
                              gradient: Thermal.gradient,
                              domain: Thermal.chartDomain,
                              sampleColor: { NSColor(Thermal.chartColor($0)) })
        case .gpu:
            let device = m.gpuHistory.selectedDevice
            return StatusPlan(kind: .gpu, sourceID: m.gpuHistory.selectedDeviceID,
                              samples: device.map { Self.samples($0.samples) },
                              timelineDuration: Self.menuBarMetricWindow,
                              timelineMaximumCount: Self.menuBarSparklineLimit,
                              glyph: device?.samples.isEmpty == false ? nil : MetricKind.gpu.icon,
                              label: device?.activity.map(Fmt.percent) ?? "N/A", widthSample: "100%",
                              color: device?.activity.map { NSColor(MetricPresentationPolicy.usageReadoutColor($0)) }
                                ?? .secondaryLabelColor,
                              animationValue: device?.activity.map { $0 * 100 },
                              gradient: MetricChartStyle.gradient(for: .gpu),
                              domain: MetricChartStyle.normalizedDomain,
                              sampleColor: { NSColor(MetricPresentationPolicy.usageChartColor($0)) },
                              showsLatestEndpoint: device?.state == .available)
        case .cpu:
            return usagePlan(.cpu, history: m.cpuHistory, fraction: m.cpuUsage)
        case .memory:
            return usagePlan(.memory, history: m.memHistory, fraction: m.memoryFraction)
        case .network:
            guard state.network.online else {
                return StatusPlan(kind: .network, label: "Offline", widthSample: "↓8888.88M",
                                  color: NSColor(Theme.warn), animationValue: nil)
            }
            let displayedDown = selectedNetworkRateUnit.displayValue(for: m.netDown)
            return StatusPlan(kind: .network,
                              samples: m.networkHistory.map {
                                  StatusRenderSignature.Sample(timestamp: $0.timestamp, value: $0.down,
                                                               sessionID: $0.sessionID)
                              },
                              timelineDuration: SystemMonitor.liveHistoryWindow,
                              label: "↓\(Fmt.fixedScaled(displayedDown))", widthSample: "↓8888.88M",
                              color: NSColor(Theme.Chart.blue),
                              animationValue: displayedDown,
                              areaGradient: Self.networkAreaGradient,
                              zeroBasedDynamicDomain: true)
        case .battery:
            let label = m.batteryLevel.map(Fmt.percent) ?? (m.hasBattery ? "—" : "AC")
            return StatusPlan(kind: .battery, glyph: batteryIcon, label: label,
                              widthSample: "100%",
                              color: NSColor(MetricPresentationPolicy.batteryReadoutColor(level: m.batteryLevel)),
                              animationValue: m.batteryLevel.map { $0 * 100 })
        case .storage:
            let free = max(0, m.diskTotal - m.diskUsed)
            return StatusPlan(kind: .storage, glyph: "internaldrive",
                              label: Fmt.fixedScaled(free), widthSample: "8888.88G",
                              color: NSColor(MetricPresentationPolicy.usageReadoutColor(m.diskFraction)),
                              animationValue: free)
        }
    }

    private func accessibilityValue(for plan: StatusPlan) -> String {
        let m = state.monitor
        switch plan.kind {
        case .temperature:
            guard m.thermal.available else { return "Temperature unavailable" }
            return "Temperature \(Int(m.thermal.cpu.rounded())) degrees Celsius"
        case .gpu:
            let device = m.gpuHistory.selectedDevice
            return "GPU \(device?.displayName ?? "unavailable") \(device?.activity.map(Fmt.percent) ?? device?.state.rawValue ?? "Unavailable")"
        case .cpu:
            return "CPU \(Fmt.percent(m.cpuUsage))"
        case .memory:
            return "Memory \(Fmt.percent(m.memoryFraction))"
        case .network:
            guard state.network.online else { return "Network offline" }
            return "Download \(Fmt.rate(m.netDown, unit: selectedNetworkRateUnit)), upload \(Fmt.rate(m.netUp, unit: selectedNetworkRateUnit))"
        case .battery:
            if let level = m.batteryLevel {
                return "Battery \(Fmt.percent(level))"
            }
            if m.hasBattery { return "Battery level unavailable" }
            return "Power connected"
        case .storage:
            return "Storage \(Fmt.size(max(0, m.diskTotal - m.diskUsed))) free"
        }
    }

    private var selectedNetworkRateUnit: NetworkRateUnit {
        let rawValue = UserDefaults.standard.string(forKey: "networkRateUnit")
        return rawValue.flatMap(NetworkRateUnit.init(rawValue:)) ?? .bytesPerSecond
    }

    private var batteryIcon: String {
        if !state.monitor.hasBattery { return "powerplug" }
        guard let level = state.monitor.batteryLevel else { return "questionmark.circle" }
        if state.monitor.batteryCharging { return "battery.100.bolt" }
        switch level {
        case ..<0.15: return "battery.0"
        case ..<0.4:  return "battery.25"
        case ..<0.65: return "battery.50"
        case ..<0.9:  return "battery.75"
        default:      return "battery.100"
        }
    }
}
