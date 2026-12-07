import Foundation
import SwiftUI

/// The Keep Awake control as a draggable, resizable tile. The eye owns the session action:
/// choosing a duration never starts one, while poking the eye starts or stops Keep Awake.
/// Lives in the same grid as the metric widgets but never
/// drives the menu-bar status item (see `menuBarKind`).
struct KeepAwakeWidget: View {
    let size: WidgetSize
    @EnvironmentObject private var keepAwake: KeepAwakeController
    @Environment(\.widgetCustomizationActive) private var customizationActive

    var body: some View {
        Group {
            if size == .large {
                KeepAwakeWatchPanel()
            } else {
                KeepAwakeCompactTile(
                    snapshot: .init(size: size, keepAwake: keepAwake, customizationActive: customizationActive),
                    keepAwake: keepAwake
                )
                .equatable()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct KeepAwakeCompactSnapshot: Equatable {
    let size: WidgetSize
    let customizationActive, active, isPaused, hasEnd: Bool
    let pauseReason, lastError: String?
    let progress: Double
    let remaining: TimeInterval?
    let endTimeLine, idleActivityStatusLine, idleActivityDelayLabel: String
    let defaultDuration: KeepAwakeDuration
    let simulateIdleActivity, idleActivityNeedsAccessibility: Bool
    let idleActivityDelayMinutes: Int
    let idleActivityPhase: IdleActivitySimulationPhase

    @MainActor
    init(size: WidgetSize, keepAwake: KeepAwakeController, customizationActive: Bool) {
        self.size = size
        self.customizationActive = customizationActive
        active = keepAwake.isActive
        isPaused = keepAwake.isPaused
        pauseReason = keepAwake.pauseReason
        hasEnd = keepAwake.activeUntil != nil
        progress = keepAwake.progressFraction ?? 0
        remaining = keepAwake.remaining
        endTimeLine = keepAwake.endTimeLine
        defaultDuration = keepAwake.defaultDuration
        lastError = keepAwake.isActive ? nil : keepAwake.lastError
        simulateIdleActivity = keepAwake.simulateIdleActivity
        idleActivityDelayMinutes = keepAwake.idleActivityDelayMinutes
        idleActivityPhase = keepAwake.idleActivityPhase
        idleActivityNeedsAccessibility = keepAwake.idleActivityNeedsAccessibility
        idleActivityStatusLine = keepAwake.idleActivityStatusLine
        idleActivityDelayLabel = keepAwake.idleActivityDelayLabel
    }

    var stateTint: Color { active ? Theme.Chart.red : Module.keepAwake.tint }
    @MainActor var remainingString: String {
        guard let remaining else { return "On" }
        return KeepAwakeController.durationString(remaining)
    }
    var countdownDetail: String {
        if isPaused, let reason = pauseReason { return "Paused · \(reason)" }
        return hasEnd ? endTimeLine : "Active Until You Stop It"
    }
    var idleActivityIcon: String {
        switch idleActivityPhase {
        case .pulsing:                     "keyboard"
        case .needsAccessibility, .failed: "exclamationmark.triangle.fill"
        default:                           "cursorarrow"
        }
    }
    var idleActivityTint: Color {
        guard simulateIdleActivity else { return .secondary }
        switch idleActivityPhase {
        case .pulsing:                     return stateTint
        case .needsAccessibility, .failed: return Theme.warn
        default:                           return .secondary
        }
    }
}

private struct KeepAwakeCompactTile: View, Equatable {
    let snapshot: KeepAwakeCompactSnapshot
    /// Un-observed reference used only inside action callbacks.
    let keepAwake: KeepAwakeController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    @Namespace private var eyeNamespace

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.snapshot == rhs.snapshot }

    private var motionReduced: Bool { reduceMotion || !surfaceActive }
    private var active: Bool { snapshot.active }

    var body: some View {
        let transition = GeraldineMotion.stateTransition(reduceMotion: motionReduced)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        let tint = snapshot.stateTint
        ZStack(alignment: .topLeading) {
            if active {
                activeLayout.transition(transition)
            } else {
                idleLayout.transition(transition)
            }
        }
        .animation(GeraldineMotion.animation(.standard, reduceMotion: motionReduced), value: active)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(10)
        .background {
            shape.fill(Theme.surfaceMuted)
                .overlay(shape.fill(tint.opacity(active ? 0.11 : 0)))
                .overlay(shape.strokeBorder(
                    active ? tint.opacity(0.40) : (snapshot.customizationActive ? Theme.accent.opacity(0.24) : .clear),
                    lineWidth: 1
                ))
                .shadow(color: active ? tint.opacity(0.12) : .clear, radius: active ? 9 : 0, y: active ? 3 : 0)
                .animation(GeraldineMotion.animation(.standard, reduceMotion: motionReduced), value: active)
        }
    }

    private var idleLayout: some View {
        let isSmall = snapshot.size == .small
        return VStack(alignment: .leading, spacing: isSmall ? 5 : 8) {
            compactHeader(title: "Keep Awake", hint: isSmall ? nil : (active ? "Poke to sleep" : "Poke to start"))
            if let lastError = snapshot.lastError {
                Label(lastError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2).foregroundStyle(Theme.warn)
                    .lineLimit(isSmall ? 2 : 1).minimumScaleFactor(0.8)
                    .accessibilityLabel("Keep Awake error").accessibilityValue(lastError)
                Spacer(minLength: 0)
            } else if isSmall {
                durationColumn(showLabel: false)
            } else {
                // Two titled zones side by side — the same split the large tile uses,
                // scaled down — so duration and idle activity read as distinct sections.
                HStack(alignment: .top, spacing: 10) {
                    durationColumn(showLabel: true).frame(width: 96)
                    idleActivitySection
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if isSmall { idleActivityRow }
        }
    }

    /// Small and medium active layouts share the draining remaining-time bar and reachable
    /// idle-activity toggle; the eye (compact header or countdown halo) is the stop control.
    private var activeLayout: some View {
        let isSmall = snapshot.size == .small
        return VStack(alignment: .leading, spacing: isSmall ? 5 : 8) {
            if isSmall {
                compactHeader(title: "Awake", tint: snapshot.stateTint)
                remainingHeadline(size: 21, indefiniteSize: 21 * 0.62, monospaced: false)
            } else {
                HStack(spacing: 10) {
                    eyeButton(isSource: false, hint: "Stops keeping your Mac awake.") {
                        CountdownHalo(progress: snapshot.hasEnd ? snapshot.progress : nil,
                                      tint: Theme.Chart.red, paused: snapshot.isPaused)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        remainingHeadline(size: 30, indefiniteSize: 22, monospaced: true)
                        Text(snapshot.countdownDetail)
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
                    }
                    Spacer(minLength: 0)
                }
            }
            // Drains like the countdown halo: the bar shows time *remaining*.
            if snapshot.hasEnd { StatBar(fraction: 1 - snapshot.progress, tint: Theme.Chart.red, height: 4) }
            Spacer(minLength: 0)
            if isSmall {
                idleActivityRow
            } else {
                HStack(spacing: 6) {
                    idleActivityRow
                    if snapshot.hasEnd {
                        extendChip("+30m", 30 * 60)
                        extendChip("+1h", 60 * 60)
                    }
                }
                .frame(height: Theme.Layout.compactHitArea)
            }
        }
    }

    /// Compact tiles use a direct menu rather than the old repeating scroll wheel. Every
    /// visible row maps to exactly one duration, so taps cannot land one item away.
    private func durationColumn(showLabel: Bool) -> some View {
        let binding = Binding(get: { snapshot.defaultDuration }, set: { keepAwake.selectDuration($0) })
        return VStack(alignment: .leading, spacing: 6) {
            if showLabel {
                HStack(spacing: 6) {
                    Image(systemName: "moon.zzz").font(.system(size: 10, weight: .semibold)).frame(width: 14)
                    Text("Awake for").font(.caption2.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.8)
                }
                .foregroundStyle(.secondary)
            }
            CompactDurationSelector(selection: binding, tint: Module.keepAwake.tint)
        }
    }

    private func eyeButton<Label: View>(isSource: Bool, hint: String,
                                        @ViewBuilder label: () -> Label) -> some View {
        Button { keepAwake.toggle() } label: { label() }
            .buttonStyle(.keepAwakeEye)
            .matchedGeometryEffect(id: "keep-awake-eye", in: eyeNamespace,
                                   properties: .frame, anchor: .center, isSource: isSource)
            .help(active ? "Poke the eyes to let your Mac sleep." : "Poke the eyes to keep your Mac awake.")
            .accessibilityLabel("Keep Awake")
            .accessibilityValue(active ? "On" : "Off")
            .accessibilityHint(hint)
    }

    /// Compact tiles keep the eye's 40pt accessibility target in chrome rather than letting
    /// that invisible target inflate the fixed row's content height.
    private func compactHeader(title: String, hint: String? = nil, tint: Color = .primary) -> some View {
        HStack(alignment: .center, spacing: 2) {
            Color.clear.frame(width: 36, height: 24)
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(tint)
                .lineLimit(1).minimumScaleFactor(0.72)
            Spacer(minLength: 4)
            if let hint {
                Text(hint).font(.caption2).foregroundStyle(.tertiary).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .frame(height: Theme.Layout.compactHitArea, alignment: .leading)
        .overlay(alignment: .leading) {
            eyeButton(isSource: true,
                      hint: active ? "Stops keeping your Mac awake." : "Keeps your Mac awake for the selected duration.") {
                KeepAwakePokeableEye(isActive: active, size: 24)
            }
            .offset(y: -4)
        }
    }

    @ViewBuilder
    private func remainingHeadline(size: CGFloat, indefiniteSize: CGFloat, monospaced: Bool) -> some View {
        if snapshot.hasEnd {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                let text = AnimatedNumberText(snapshot.remainingString, value: snapshot.remaining ?? 0)
                    .font(.rounded(size, .bold)).foregroundStyle(Theme.Chart.red)
                if monospaced { text.monospacedDigit() } else { text }
                Text("left").font(.caption).foregroundStyle(.secondary)
            }
        } else {
            Text("No Time Limit").font(.rounded(indefiniteSize, .semibold)).foregroundStyle(Theme.Chart.red)
        }
    }

    private func idleHeaderRow<Tint: ShapeStyle>(_ title: String, font: Font, tint: Tint,
                                                 scale: CGFloat, grantBeforeSpacer: Bool,
                                                 grantHelp: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: snapshot.idleActivityIcon)
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(snapshot.idleActivityTint).frame(width: 14)
            Text(title).font(font).foregroundStyle(tint).lineLimit(1).minimumScaleFactor(scale)
            if grantBeforeSpacer, snapshot.idleActivityNeedsAccessibility { grantAccessButton(help: grantHelp) }
            Spacer(minLength: 4)
            if !grantBeforeSpacer, snapshot.idleActivityNeedsAccessibility { grantAccessButton(help: grantHelp) }
            idleActivitySwitch
        }
        .frame(height: Theme.Layout.compactHitArea)
    }

    private var idleActivityRow: some View {
        idleHeaderRow("Stay active", font: .caption2.weight(.semibold), tint: .secondary, scale: 0.8,
                      grantBeforeSpacer: true,
                      grantHelp: "Grant Accessibility access so Geraldine can simulate activity")
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Idle Activity")
            .accessibilityValue(snapshot.idleActivityStatusLine)
    }

    /// The medium tile's grouped idle-activity module: labeled switch + delay chips.
    private var idleActivitySection: some View {
        let enabled = snapshot.simulateIdleActivity
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
        return VStack(alignment: .leading, spacing: 6) {
            idleHeaderRow("Stay Active", font: .caption.weight(.semibold), tint: .primary, scale: 0.7,
                          grantBeforeSpacer: false, grantHelp: "Grant Accessibility access")
            Spacer(minLength: 0)
            HStack(spacing: 8) {
                // The narrow medium column can't spare room for "Active after", so the glyph leads the chips.
                Image(systemName: "timer").font(.system(size: 10, weight: .semibold))
                    .frame(width: 14).foregroundStyle(.secondary)
                HStack(spacing: 3) {
                    ForEach(KeepAwakeController.idleActivityDelayOptions, id: \.self) { minutes in
                        let selected = snapshot.idleActivityDelayMinutes == minutes
                        let unit = minutes == 1 ? "" : "s"
                        Button { keepAwake.idleActivityDelayMinutes = minutes } label: { chipLabel("\(minutes)m") }
                            .buttonStyle(KeepAwakeChipStyle(tint: snapshot.idleActivityTint, isSelected: selected))
                            .help("Start Idle Activity after \(minutes) minute\(unit)")
                            .accessibilityLabel("Idle Activity after \(minutes) minute\(unit)")
                            .accessibilityAddTraits(selected ? [.isSelected] : [])
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 0)
            }
            .frame(height: Theme.Layout.compactHitArea)
            .opacity(enabled ? 1 : 0.45)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.045), in: shape)
        .overlay(shape.strokeBorder(snapshot.idleActivityTint.opacity(enabled ? 0.24 : 0.10), lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Idle Activity")
        .accessibilityValue(snapshot.idleActivityStatusLine)
    }

    private func grantAccessButton(help: String) -> some View {
        Button("Grant") { keepAwake.refreshIdleActivityAccess(prompt: true) }
            .font(.caption2.weight(.semibold)).buttonStyle(.quiet(Theme.warn, compact: true)).help(help)
    }

    private var idleActivitySwitch: some View {
        let on = snapshot.simulateIdleActivity
        return Button {
            withAnimation(.snappy(duration: 0.18)) { keepAwake.simulateIdleActivity.toggle() }
        } label: {
            ZStack {
                Capsule().fill(on ? snapshot.idleActivityTint.opacity(0.78) : Color.primary.opacity(0.12))
                Circle().fill(.white).shadow(color: .black.opacity(0.22), radius: 1, y: 1)
                    .padding(2).offset(x: on ? 8 : -8)
            }
            .frame(width: 34, height: 18).contentShape(Capsule())
        }
        .buttonStyle(.plain).pointingHandCursor()
        .help("Enable Idle Activity after \(snapshot.idleActivityDelayLabel)")
        .accessibilityLabel("Idle Activity").accessibilityValue(snapshot.idleActivityStatusLine)
        .accessibilityAddTraits(on ? [.isSelected] : [])
    }

    /// One shared chip metric so the delay and extend actions sit on the same 22pt line.
    private func chipLabel(_ text: String) -> some View {
        Text(text).font(.caption2.monospacedDigit().weight(.semibold)).fixedSize()
            .padding(.horizontal, 5).frame(minWidth: 24, minHeight: 22).contentShape(Capsule())
    }

    private func extendChip(_ label: String, _ seconds: TimeInterval) -> some View {
        Button { keepAwake.extend(by: seconds) } label: { chipLabel(label) }
            .buttonStyle(KeepAwakeChipStyle(tint: Theme.bad, isSelected: false, outlined: true))
            .help("Add \(label) to the current session").accessibilityLabel("Add \(label)")
    }
}

/// The approved ImageGen-derived Keep Awake surface shared by the main app and the
/// full-width popover widget. Keeping one owner prevents either surface drifting back
/// to the old card-and-button treatment.
struct KeepAwakeWatchPanel: View {
    @EnvironmentObject private var keepAwake: KeepAwakeController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static let faceFill = LinearGradient(
        colors: [Color(red: 0.145, green: 0.155, blue: 0.185), Color(red: 0.075, green: 0.082, blue: 0.102)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )

    var body: some View {
        let active = keepAwake.isActive
        let remainingText: String? = !active ? nil
            : (keepAwake.remaining.map { "\(KeepAwakeController.durationString($0)) left" } ?? "Until stopped")
        let outer = RoundedRectangle(cornerRadius: 22, style: .continuous)
        GeometryReader { proxy in
            HStack(spacing: 12) {
                KeepAwakeTimeField(
                    isActive: active, isPaused: keepAwake.isPaused,
                    progress: keepAwake.activeUntil != nil ? keepAwake.progressFraction : nil,
                    durationSeconds: active ? keepAwake.activeDuration : keepAwake.defaultDuration.seconds,
                    durationLabel: keepAwake.defaultDuration.label, remainingText: remainingText,
                    keepAwake: keepAwake
                )
                .equatable()
                .frame(width: min(max(proxy.size.width * 0.39, 214), 252))

                VStack(spacing: 7) {
                    HoneycombDurationSelector(
                        selection: active ? keepAwake.activeDurationOption : keepAwake.defaultDuration,
                        isSessionActive: active, keepAwake: keepAwake
                    )
                    .equatable()
                    StayActiveWatchControl(
                        isEnabled: keepAwake.simulateIdleActivity,
                        delayMinutes: keepAwake.idleActivityDelayMinutes,
                        phase: keepAwake.idleActivityPhase,
                        error: keepAwake.idleActivityError,
                        needsAccessibility: keepAwake.idleActivityNeedsAccessibility,
                        keepAwake: keepAwake
                    )
                    .equatable()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .overlay(alignment: .bottomLeading) {
                if !active, let lastError = keepAwake.lastError {
                    Label(lastError, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption2).foregroundStyle(Theme.warn).lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.48), in: Capsule())
                        .accessibilityLabel("Keep Awake error").accessibilityValue(lastError)
                }
            }
        }
        .frame(height: 224).padding(12)
        .background {
            outer.fill(Self.faceFill)
                .overlay {
                    outer.strokeBorder(active ? Theme.Chart.red.opacity(0.72) : .white.opacity(0.14),
                                       lineWidth: active ? 1.5 : 1)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(.white.opacity(0.055), lineWidth: 1).padding(3)
                }
                .shadow(color: .black.opacity(0.38), radius: 12, y: 7)
        }
        .animation(GeraldineMotion.animation(.standard, reduceMotion: reduceMotion), value: active)
        .accessibilityElement(children: .contain).accessibilityLabel("Keep Awake controls")
    }
}

/// Capsule chip for the widget's inline options: one layer of chrome at a fixed 22pt
/// line, unlike full-size button styles whose 40pt targets would inflate fixed rows.
private struct KeepAwakeChipStyle: ButtonStyle {
    let tint: Color
    var isSelected = false
    var outlined = false

    func makeBody(configuration: Configuration) -> some View {
        BodyView(configuration: configuration, tint: tint, isSelected: isSelected, outlined: outlined)
    }

    private struct BodyView: View {
        let configuration: ButtonStyleConfiguration
        let tint: Color
        let isSelected, outlined: Bool
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.isFocused) private var isFocused
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var isHovered = false

        var body: some View {
            let focused = isFocused && isEnabled
            let fill: Color = configuration.isPressed ? tint.opacity(0.24)
                : isSelected ? tint.opacity(0.16)
                : outlined ? tint.opacity(isHovered ? 0.18 : 0.12)
                : (isHovered ? tint.opacity(0.10) : .clear)
            configuration.label
                .foregroundStyle((isSelected || outlined) ? tint : (isHovered ? .primary : .secondary))
                .background(fill, in: Capsule())
                .overlay {
                    Capsule().strokeBorder(
                        focused ? Theme.focusRing : (isSelected || outlined ? tint.opacity(0.30) : .clear),
                        lineWidth: focused ? 2 : 1
                    )
                }
                .scaleEffect(configuration.isPressed && !reduceMotion ? GeraldineMotion.pressScale : 1)
                .opacity(isEnabled ? 1 : 0.5)
                .focusEffectDisabled()
                .onHover { isHovered = isEnabled && $0 }
                .onChange(of: isEnabled) { _, enabled in if !enabled { isHovered = false } }
                .animation(GeraldineMotion.animation(.quick, reduceMotion: reduceMotion), value: configuration.isPressed)
                .animation(GeraldineMotion.animation(.quick, reduceMotion: reduceMotion), value: isHovered)
                .pointingHandCursor()
        }
    }
}

/// Compact widgets show the current duration and open a direct grid of discrete targets,
/// avoiding the repeating-wheel recentering race in the previous selector.
private struct CompactDurationSelector: View {
    private static let columns = Array(repeating: GridItem(.fixed(48), spacing: 6), count: 4)
    @Binding var selection: KeepAwakeDuration
    let tint: Color
    @State private var isChoosing = false

    var body: some View {
        Button { isChoosing.toggle() } label: {
            HStack(spacing: 5) {
                Text(selection.shortLabel).font(.caption.monospacedDigit().weight(.bold))
                Spacer(minLength: 2)
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold))
            }
            .foregroundStyle(tint).padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 28)
            .background(tint.opacity(0.14), in: Capsule())
            .overlay { Capsule().strokeBorder(tint.opacity(0.34), lineWidth: 1) }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain).pointingHandCursor().frame(height: 30)
        .popover(isPresented: $isChoosing, arrowEdge: .trailing) {
            LazyVGrid(columns: Self.columns, spacing: 6) {
                ForEach(KeepAwakeDuration.allCases) { duration in
                    let selected = duration == selection
                    Button {
                        selection = duration
                        isChoosing = false
                    } label: {
                        Text(duration.shortLabel)
                            .font(.caption.monospacedDigit().weight(selected ? .bold : .semibold))
                            .foregroundStyle(selected ? .white : .primary)
                            .frame(width: 48, height: 34)
                            .background(selected ? tint : Color.primary.opacity(0.07), in: Capsule())
                    }
                    .buttonStyle(.plain).pointingHandCursor()
                    .accessibilityLabel(duration.label)
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
            .padding(10)
        }
        .help("Choose how long Geraldine should keep this Mac awake")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Keep Awake duration").accessibilityValue(selection.label)
    }
}

/// ImageGen-inspired time field: discrete capsules follow a rounded-square perimeter.
/// Timed sessions keep remaining capsules bright while elapsed capsules become graphite.
private struct KeepAwakeTimeField: View, Equatable {
    private struct Marker {
        let x, y: CGFloat
        let rotation: Double
    }

    let isActive, isPaused: Bool
    let progress: Double?
    let durationSeconds: TimeInterval?
    let durationLabel: String
    let remainingText: String?
    let keepAwake: KeepAwakeController

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isActive == rhs.isActive && lhs.isPaused == rhs.isPaused
            && lhs.brightCount == rhs.brightCount && lhs.durationSeconds == rhs.durationSeconds
            && lhs.durationLabel == rhs.durationLabel && lhs.remainingText == rhs.remainingText
    }

    private static let markers: [Marker] = {
        var result: [Marker] = []
        func add(_ x: CGFloat, _ y: CGFloat, _ r: Double) { result.append(.init(x: x / 218, y: y / 220, rotation: r)) }
        [54, 76, 98, 120, 142, 164].forEach { add(CGFloat($0), 18, 0) }
        add(184, 24, 28)
        add(196, 40, 58)
        // Leave the cardinal point open for the quarter label instead of painting underneath it.
        [62, 86, 134, 158].forEach { add(202, CGFloat($0), 90) }
        add(196, 180, 122)
        add(184, 196, 152)
        [164, 142, 120, 98, 76, 54].forEach { add(CGFloat($0), 202, 180) }
        add(34, 196, 208)
        add(22, 180, 238)
        [158, 134, 86, 62].forEach { add(16, CGFloat($0), 270) }
        add(22, 40, 302)
        add(34, 24, 332)
        return result
    }()

    private static let quarterPositions: [(x: CGFloat, y: CGFloat)] = [
        (0.50, 0.05), (0.94, 0.50), (0.50, 0.95), (0.07, 0.50)
    ]

    /// Built once: the field repaints all 32 markers on every countdown tick.
    private static let brightMarkerFill = LinearGradient(
        colors: [Color(red: 1.00, green: 0.57, blue: 0.43), Color(red: 1.00, green: 0.29, blue: 0.32)],
        startPoint: .top, endPoint: .bottom
    )
    private static let dimMarkerFill = LinearGradient(
        colors: [Color(red: 0.19, green: 0.20, blue: 0.24), Color(red: 0.08, green: 0.09, blue: 0.11)],
        startPoint: .top, endPoint: .bottom
    )

    private var brightCount: Int {
        guard isActive else { return 0 }
        guard let progress else { return Self.markers.count }
        let remaining = min(1, max(0, 1 - progress))
        return Int((remaining * Double(Self.markers.count)).rounded(.up))
    }

    var body: some View {
        let lit = brightCount
        GeometryReader { proxy in
            let markerWidth = max(8, proxy.size.width * 0.043)
            let markerHeight = max(17, proxy.size.height * 0.09)
            let eyeSize = min(proxy.size.width * 0.56, proxy.size.height * 0.58)
            ZStack {
                ForEach(Self.markers.indices, id: \.self) { index in
                    let marker = Self.markers[index]
                    let bright = index < lit
                    Capsule()
                        .fill(bright ? Self.brightMarkerFill : Self.dimMarkerFill)
                        .overlay { Capsule().strokeBorder(.white.opacity(bright ? 0.24 : 0.045), lineWidth: 0.7) }
                        .shadow(color: bright ? Theme.Chart.red.opacity(0.52) : .black.opacity(0.48),
                                radius: bright ? 4 : 2, y: 2)
                        .frame(width: markerWidth, height: markerHeight)
                        .rotationEffect(.degrees(marker.rotation))
                        .position(x: marker.x * proxy.size.width, y: marker.y * proxy.size.height)
                }
                if let seconds = durationSeconds {
                    ForEach(0..<4, id: \.self) { index in
                        let pos = Self.quarterPositions[index]
                        Text(KeepAwakeTimeMarkerFormatter.string(seconds: seconds * Double(index) / 4))
                            .font(.system(size: 9.5, weight: .semibold, design: .rounded)).monospacedDigit()
                            .foregroundStyle(.white.opacity(0.72))
                            .padding(.horizontal, 3.5).padding(.vertical, 0.5)
                            .background(.black.opacity(0.42), in: Capsule())
                            .position(x: proxy.size.width * pos.x, y: proxy.size.height * pos.y)
                    }
                }
                Button { keepAwake.toggle() } label: {
                    ZStack {
                        Circle().fill(.black.opacity(0.30))
                            .frame(width: eyeSize + 16, height: eyeSize + 16).blur(radius: 5)
                        KeepAwakePokeableEye(isActive: isActive && !isPaused, size: eyeSize)
                    }
                    .contentShape(Circle())
                }
                .buttonStyle(.keepAwakeEye)
                .help(isActive ? "Poke the eye to let your Mac sleep" : "Poke the eye to keep your Mac awake")
                .accessibilityLabel("Keep Awake")
                .accessibilityValue(isActive ? "\(isPaused ? "Paused" : "On")\(remainingText.map { ", \($0)" } ?? "")" : "Off")
                .accessibilityHint(isActive ? "Stops keeping this Mac awake." : "Starts Keep Awake for \(durationLabel).")
                if isPaused {
                    KeepAwakePauseBadge(diameter: 24, iconSize: 10, backgroundOpacity: 0.70)
                        .offset(x: eyeSize * 0.36, y: eyeSize * 0.36).accessibilityHidden(true)
                }
                if let remainingText {
                    Text(remainingText)
                        .font(.caption2.monospacedDigit().weight(.bold)).foregroundStyle(.white.opacity(0.86))
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.58), in: Capsule())
                        .overlay { Capsule().strokeBorder(Theme.Chart.red.opacity(0.30), lineWidth: 0.7) }
                        .position(x: proxy.size.width * 0.50, y: proxy.size.height * 0.155)
                        .accessibilityHidden(true)
                }
            }
        }
        .animation(.linear(duration: 0.35), value: lit)
    }
}

enum KeepAwakeTimeMarkerFormatter {
    static func string(seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        let hours = total / 3_600
        let minutes = (total % 3_600) / 60
        let remainder = total % 60
        if hours > 0 {
            return remainder == 0
                ? String(format: "%d:%02d", hours, minutes)
                : String(format: "%d:%02d:%02d", hours, minutes, remainder)
        }
        return remainder > 0 ? String(format: "%d:%02d", minutes, remainder) : "\(minutes)m"
    }
}

/// Eight direct, non-overlapping targets in the same 2–3–3 spatial rhythm as the
/// ImageGen concept. While active, a new choice restarts the current session at
/// that duration so the selected node, exact countdown, and perimeter stay coherent.
private struct HoneycombDurationSelector: View, Equatable {
    private static let rows: [[KeepAwakeDuration]] = [
        [.tenMinutes, .thirtyMinutes],
        [.oneHour, .twoHours, .fourHours],
        [.eightHours, .twelveHours, .indefinitely]
    ]
    private static let selectedFill = LinearGradient(
        colors: [Color(red: 0.25, green: 0.13, blue: 0.12), Color(red: 0.11, green: 0.08, blue: 0.09)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )
    private static let idleFill = LinearGradient(
        colors: [Color(red: 0.18, green: 0.19, blue: 0.23), Color(red: 0.075, green: 0.08, blue: 0.10)],
        startPoint: .topLeading, endPoint: .bottomTrailing
    )

    let selection: KeepAwakeDuration?
    let isSessionActive: Bool
    let keepAwake: KeepAwakeController

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.selection == rhs.selection && lhs.isSessionActive == rhs.isSessionActive
    }

    var body: some View {
        VStack(spacing: -8) {
            ForEach(Self.rows.indices, id: \.self) { rowIndex in
                HStack(spacing: 7) {
                    ForEach(Self.rows[rowIndex]) { durationButton($0) }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .help(isSessionActive ? "Choose a new duration for the current session"
              : "Choose a duration, then poke the eye")
        .accessibilityElement(children: .contain).accessibilityLabel("Keep Awake duration")
    }

    private func durationButton(_ duration: KeepAwakeDuration) -> some View {
        let selected = duration == selection
        return Button { keepAwake.selectDuration(duration) } label: {
            Text(duration.shortLabel)
                .font(.rounded(16, selected ? .bold : .semibold)).monospacedDigit()
                .foregroundStyle(selected ? Theme.Chart.red : .white.opacity(0.82))
                .frame(width: 56, height: 56)
                .background {
                    Circle().fill(selected ? Self.selectedFill : Self.idleFill)
                        .overlay {
                            Circle().strokeBorder(selected ? Theme.Chart.red : .white.opacity(0.13),
                                                  lineWidth: selected ? 2.5 : 1)
                        }
                        .overlay {
                            Circle().strokeBorder(.white.opacity(selected ? 0.15 : 0.06), lineWidth: 1).padding(3)
                        }
                        .shadow(color: selected ? Theme.Chart.red.opacity(0.34) : .black.opacity(0.58),
                                radius: selected ? 6 : 4, y: 3)
                }
                .contentShape(Circle())
        }
        .buttonStyle(HoneycombPressStyle())
        .accessibilityLabel(duration.label)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

private struct HoneycombPressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.91 : 1)
            .brightness(configuration.isPressed ? 0.06 : 0)
            .animation(GeraldineMotion.animation(.quick, reduceMotion: reduceMotion), value: configuration.isPressed)
            .pointingHandCursor()
    }
}

/// The only available idle-activity delays are intentionally visible at once.
/// The label owns enable/disable; the lower segmented strip chooses 1m, 2m, or 5m.
private struct StayActiveWatchControl: View, Equatable {
    let isEnabled: Bool
    let delayMinutes: Int
    let phase: IdleActivitySimulationPhase
    let error: String?
    let needsAccessibility: Bool
    let keepAwake: KeepAwakeController

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isEnabled == rhs.isEnabled && lhs.delayMinutes == rhs.delayMinutes
            && lhs.phase == rhs.phase && lhs.error == rhs.error
            && lhs.needsAccessibility == rhs.needsAccessibility
    }

    var body: some View {
        let hasFailure = isEnabled && (phase == .failed || phase == .needsAccessibility)
        let indicator = hasFailure ? Theme.warn : (isEnabled ? Theme.Chart.red : .white.opacity(0.24))
        VStack(spacing: 5) {
            HStack(spacing: 7) {
                Rectangle().fill(.white.opacity(0.18)).frame(height: 1)
                Button { keepAwake.simulateIdleActivity.toggle() } label: {
                    HStack(spacing: 5) {
                        Circle().fill(indicator).frame(width: 7, height: 7)
                            .shadow(color: (hasFailure || isEnabled) ? indicator.opacity(0.48) : .clear, radius: 3)
                        Text("Stay Active").font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.72))
                    }
                }
                .buttonStyle(.plain).pointingHandCursor()
                Rectangle().fill(.white.opacity(0.18)).frame(height: 1)
            }
            HStack(spacing: 0) {
                ForEach(KeepAwakeController.idleActivityDelayOptions, id: \.self) { minutes in
                    let selected = delayMinutes == minutes
                    let highlighted = isEnabled && selected
                    Button { keepAwake.idleActivityDelayMinutes = minutes } label: {
                        Text("\(minutes)m")
                            .font(.rounded(13, selected ? .bold : .semibold)).monospacedDigit()
                            .foregroundStyle(highlighted ? Theme.Chart.red
                                             : .white.opacity(isEnabled ? 0.72 : (selected ? 0.55 : 0.38)))
                            .frame(maxWidth: .infinity, minHeight: 28)
                            .background(highlighted ? Theme.Chart.red.opacity(0.14)
                                        : (selected ? .white.opacity(0.055) : Color.clear), in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).pointingHandCursor()
                    .accessibilityLabel("Stay Active after \(minutes) minute\(minutes == 1 ? "" : "s")")
                    .accessibilityAddTraits(selected ? [.isSelected] : [])
                }
            }
            .padding(3)
            .background(.black.opacity(0.24), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.15), lineWidth: 1))
            .disabled(!isEnabled)
            if needsAccessibility {
                Button("Grant Accessibility Access") { keepAwake.refreshIdleActivityAccess(prompt: true) }
                    .font(.caption2.weight(.semibold)).foregroundStyle(Theme.warn).buttonStyle(.plain)
            } else if isEnabled, phase == .failed {
                Label(error ?? "Stay Active unavailable", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2.weight(.semibold)).foregroundStyle(Theme.warn).lineLimit(1)
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Stay Active")
        .accessibilityValue(hasFailure ? (error ?? "Unavailable")
                            : (isEnabled ? "On after \(delayMinutes) minute\(delayMinutes == 1 ? "" : "s")" : "Off"))
    }
}

private struct KeepAwakePauseBadge: View {
    let diameter, iconSize: CGFloat
    let backgroundOpacity: Double

    var body: some View {
        Image(systemName: "pause.fill").font(.system(size: iconSize, weight: .bold)).foregroundStyle(.white)
            .frame(width: diameter, height: diameter)
            .background(Color.black.opacity(backgroundOpacity), in: Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.16), lineWidth: 1))
    }
}

/// A compact, eye-centred progress display for an active Keep Awake session. Timed sessions
/// drain clockwise; indefinite sessions keep a calm full halo rather than implying a fake end.
private struct CountdownHalo: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    let progress: Double?
    let tint: Color
    let paused: Bool

    var body: some View {
        let remaining = progress.map { min(1, max(0, 1 - $0)) } ?? 1
        let reduced = reduceMotion || !surfaceActive
        ZStack {
            Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 4)
            if progress != nil {
                Circle().trim(from: 0, to: remaining)
                    .stroke(AngularGradient(colors: [tint.opacity(0.45), tint], center: .center),
                            style: StrokeStyle(lineWidth: 4, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            } else {
                Circle().strokeBorder(tint.opacity(0.42), lineWidth: 4)
            }
            KeepAwakePokeableEye(isActive: !paused, size: 44)
        }
        .frame(width: 62, height: 62).opacity(paused ? 0.72 : 1)
        .overlay(alignment: .bottomTrailing) {
            if paused { KeepAwakePauseBadge(diameter: 18, iconSize: 8, backgroundOpacity: 0.42) }
        }
        .animation(GeraldineMotion.animation(.standard, reduceMotion: reduced), value: remaining)
        .animation(GeraldineMotion.animation(.quick, reduceMotion: reduced), value: paused)
        .accessibilityHidden(true)
    }
}
