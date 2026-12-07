import SwiftUI
import AppKit

// MARK: - Pointing-hand cursor & interactive chrome

/// Shows the macOS pointing-hand cursor while hovered and pops cleanly on exit/disappear.
private struct PointingHandCursor: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .onHover { inside in
                guard isEnabled else { clear(); return }
                guard inside != hovering else { return }
                hovering = inside
                if inside { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
            .onChange(of: isEnabled) { _, enabled in if !enabled { clear() } }
            .onDisappear { clear() }
    }

    private func clear() {
        if hovering { NSCursor.pop(); hovering = false }
    }
}

private struct InteractiveChromeModifier<ShapeType: InsettableShape>: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let shape: ShapeType
    let isPressed: Bool
    let isHovered: Binding<Bool>?
    let defaultBorder: Color
    let defaultBorderWidth: CGFloat
    let scaleOnPress: Bool
    let liftOnHover: Bool
    let disabledOpacity: Double
    let animateFocus: Bool

    func body(content: Content) -> some View {
        let hovered = isHovered?.wrappedValue ?? false
        let focused = isFocused && isEnabled
        let quick = GeraldineMotion.animation(.quick, reduceMotion: reduceMotion)
        content
            .overlay {
                shape.strokeBorder(focused ? Theme.focusRing : defaultBorder,
                                   lineWidth: focused ? 2 : defaultBorderWidth)
            }
            .scaleEffect(scaleOnPress && isPressed && isEnabled && !reduceMotion ? GeraldineMotion.pressScale : 1)
            .offset(y: liftOnHover && hovered && !isPressed && !reduceMotion ? -1 : 0)
            .opacity(isEnabled ? 1 : disabledOpacity)
            .contentShape(shape)
            .focusEffectDisabled()
            .onHover { isHovered?.wrappedValue = isEnabled && $0 }
            .onChange(of: isEnabled) { _, enabled in if !enabled { isHovered?.wrappedValue = false } }
            .animation(quick, value: isPressed)
            .animation(quick, value: hovered)
            .animation(animateFocus ? quick : nil, value: isFocused)
            .pointingHandCursor()
    }
}

extension View {
    /// Cue that the view can be poked: the cursor becomes a pointing hand on hover.
    func pointingHandCursor() -> some View { modifier(PointingHandCursor()) }

    func geraldineInteractiveChrome<S: InsettableShape>(
        in shape: S,
        isPressed: Bool,
        isHovered: Binding<Bool>? = nil,
        defaultBorder: Color = .clear,
        defaultBorderWidth: CGFloat = 1,
        scaleOnPress: Bool = true,
        liftOnHover: Bool = false,
        disabledOpacity: Double = 0.82,
        animateFocus: Bool = false
    ) -> some View {
        modifier(InteractiveChromeModifier(
            shape: shape, isPressed: isPressed, isHovered: isHovered,
            defaultBorder: defaultBorder, defaultBorderWidth: defaultBorderWidth,
            scaleOnPress: scaleOnPress, liftOnHover: liftOnHover,
            disabledOpacity: disabledOpacity, animateFocus: animateFocus
        ))
    }
}

// MARK: - Binding & time-formatting helpers

extension Binding where Value == Bool {
    /// Reflects whether an optional binding is non-nil, clearing it when dismissed.
    static func isPresent<T>(_ value: Binding<T?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }
}

@MainActor
enum CachedTimeFormat {
    private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter
    }()

    static func shortTime(_ date: Date) -> String { shortTimeFormatter.string(from: date) }
}

// MARK: - Card

enum CardTier {
    case base, raised, floating
    case tinted(Color)
    /// Calm content surface: solid fill, no border, no shadow.
    case quiet
    /// The one strong surface per page: material fill, tinted light wash, and floating shadow.
    case hero(Color)
}

enum AdaptiveMaterialTier { case ultraThin, thin, regular }

private struct AdaptiveMaterialBackground<ShapeType: Shape>: ViewModifier {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let tier: AdaptiveMaterialTier
    let shape: ShapeType

    func body(content: Content) -> some View { content.background { shape.fill(backgroundStyle) } }

    private var backgroundStyle: AnyShapeStyle {
        if reduceTransparency || colorSchemeContrast == .increased {
            switch tier {
            case .ultraThin: return AnyShapeStyle(Theme.surfaceBase)
            case .thin: return AnyShapeStyle(Theme.surfaceRaised)
            case .regular: return AnyShapeStyle(Theme.surfaceFloating)
            }
        }
        switch tier {
        case .ultraThin: return AnyShapeStyle(.ultraThinMaterial)
        case .thin: return AnyShapeStyle(.thinMaterial)
        case .regular: return AnyShapeStyle(.regularMaterial)
        }
    }
}

/// Behind-window vibrancy for the app shell sidebar.
struct VibrantSidebarBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        if reduceTransparency || colorSchemeContrast == .increased {
            Theme.sidebar
        } else {
            BehindWindowMaterial(material: .sidebar).overlay(Theme.sidebar.opacity(0.45))
        }
    }
}

private struct BehindWindowMaterial: NSViewRepresentable {
    let material: NSVisualEffectView.Material

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) { nsView.material = material }
}

struct CardBackground: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var isHovered = false

    var padding: CGFloat = 18
    var tier: CardTier = .raised
    var interactive = false
    var cornerRadius: CGFloat = Theme.Radius.card

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let shadow = shadowMetrics
        content
            .padding(padding)
            .background { shape.fill(backgroundStyle).overlay { shape.fill(tintOverlay) } }
            .overlay { shape.strokeBorder(outlineStyle, lineWidth: hoverActive ? 1.2 : 1) }
            .shadow(color: shadow.color, radius: shadow.radius, y: shadow.y)
            .offset(y: hoverActive && !reduceMotion ? -1 : 0)
            .animation(GeraldineMotion.animation(.quick, reduceMotion: reduceMotion), value: isHovered)
            .onHover { inside in if interactive { isHovered = isEnabled && inside } }
            .onChange(of: isEnabled) { _, enabled in if !enabled { isHovered = false } }
    }

    private var hoverActive: Bool { interactive && isEnabled && isHovered }
    private var isDark: Bool { colorScheme == .dark }

    private var backgroundStyle: AnyShapeStyle {
        if reduceTransparency || colorSchemeContrast == .increased {
            switch tier {
            case .quiet, .base: return AnyShapeStyle(Theme.surfaceBase)
            case .raised, .tinted: return AnyShapeStyle(Theme.surfaceRaised)
            case .floating, .hero: return AnyShapeStyle(Theme.surfaceFloating)
            }
        }
        switch tier {
        case .quiet: return AnyShapeStyle(hoverActive ? Theme.surfaceRaised : Theme.surfaceBase)
        case .base: return AnyShapeStyle(.ultraThinMaterial)
        case .raised, .tinted: return AnyShapeStyle(.thinMaterial)
        case .floating, .hero: return AnyShapeStyle(.regularMaterial)
        }
    }

    private var tintOverlay: AnyShapeStyle {
        switch tier {
        case .tinted(let tint):
            return AnyShapeStyle(Theme.decorativeFill(tint, strength: isDark ? .standard : .subtle))
        case .hero(let tint):
            return AnyShapeStyle(RadialGradient(
                colors: [tint.opacity(isDark ? 0.20 : 0.13), .clear],
                center: UnitPoint(x: 0.10, y: 0.42), startRadius: 0, endRadius: 460
            ))
        default:
            return AnyShapeStyle(Color.clear)
        }
    }

    private var outlineStyle: AnyShapeStyle {
        if colorSchemeContrast == .increased {
            return AnyShapeStyle(isDark ? Color.white.opacity(0.34) : Color.black.opacity(0.24))
        }
        switch tier {
        case .quiet:
            return AnyShapeStyle(hoverActive ? Theme.separator : Color.clear)
        case .hero(let tint):
            return AnyShapeStyle(LinearGradient(
                colors: [tint.opacity(isDark ? 0.55 : 0.40), tint.opacity(0.07)],
                startPoint: .topLeading, endPoint: .bottomTrailing
            ))
        default:
            return AnyShapeStyle(isDark
                ? Color.white.opacity(hoverActive ? 0.15 : 0.09)
                : Color.black.opacity(hoverActive ? 0.10 : 0.06))
        }
    }

    private var shadowMetrics: (color: Color, radius: CGFloat, y: CGFloat) {
        let boost = hoverActive ? 0.04 : 0
        let baseOpacity = isDark ? Theme.Shadow.darkBaseOpacity : Theme.Shadow.lightBaseOpacity
        let (opacity, radius, y): (Double, CGFloat, CGFloat) = switch tier {
        case .quiet:
            hoverActive ? (baseOpacity, Theme.Shadow.baseRadius, Theme.Shadow.baseY) : (0, 0, 0)
        case .base:
            (baseOpacity + boost, Theme.Shadow.baseRadius, Theme.Shadow.baseY)
        case .raised, .tinted:
            ((isDark ? Theme.Shadow.darkRaisedOpacity : Theme.Shadow.lightRaisedOpacity) + boost,
             hoverActive ? 12 : Theme.Shadow.raisedRadius,
             hoverActive ? 4 : Theme.Shadow.raisedY)
        case .floating, .hero:
            ((isDark ? Theme.Shadow.darkFloatingOpacity : Theme.Shadow.lightFloatingOpacity) + boost,
             hoverActive ? 20 : Theme.Shadow.floatingRadius,
             hoverActive ? 8 : Theme.Shadow.floatingY)
        }
        let color: Color = if case .hero(let tint) = tier {
            tint.opacity(isDark ? 0.30 : 0.18)
        } else {
            .black.opacity(opacity)
        }
        return (color, radius, y)
    }
}

/// Button style giving real `Button` controls interactive card chrome, focus, press, and cursor semantics.
struct ActionableCardButtonStyle: ButtonStyle {
    var padding: CGFloat = 18
    var tier: CardTier = .raised
    var cornerRadius: CGFloat = Theme.Radius.card

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        configuration.label
            .interactiveCard(padding: padding, tier: tier, cornerRadius: cornerRadius)
            .geraldineInteractiveChrome(in: shape, isPressed: configuration.isPressed,
                                        defaultBorder: .clear, defaultBorderWidth: 2,
                                        disabledOpacity: 0.50, animateFocus: true)
    }
}

extension View {
    func adaptiveMaterialBackground<S: Shape>(_ tier: AdaptiveMaterialTier, in shape: S) -> some View {
        modifier(AdaptiveMaterialBackground(tier: tier, shape: shape))
    }

    func card(padding: CGFloat = 18, tier: CardTier = .raised, cornerRadius: CGFloat = Theme.Radius.card) -> some View {
        modifier(CardBackground(padding: padding, tier: tier, cornerRadius: cornerRadius))
    }

    func interactiveCard(padding: CGFloat = 18, tier: CardTier = .raised, cornerRadius: CGFloat = Theme.Radius.card) -> some View {
        modifier(CardBackground(padding: padding, tier: tier, interactive: true, cornerRadius: cornerRadius))
    }
}

// MARK: - Animated numeric text

struct AnimatedNumberText: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive

    var text: String
    var value: Double
    var animation: Animation?

    @State private var renderedText: String
    @State private var renderedValue: Double
    @State private var reservedRunWidths: [Int: Int]
    @State private var segments: [AnimatedNumberLayout.Segment]
    @State private var lastAnimatedAt: TimeInterval = 0

    init(_ text: String, value: Double, animation: Animation? = nil) {
        let safeValue = value.isFinite ? value : 0
        let widths = AnimatedNumberLayout.numberRunWidths(in: text)
        self.text = text
        self.value = safeValue
        self.animation = animation
        _renderedText = State(initialValue: text)
        _renderedValue = State(initialValue: safeValue)
        _reservedRunWidths = State(initialValue: widths)
        _segments = State(initialValue: AnimatedNumberLayout.makeSegments(
            previous: text, current: text, reservedRunWidths: widths
        ))
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 0) {
            ForEach(segments) { segment in
                switch segment.kind {
                case .literal(let previous, let current):
                    ZStack(alignment: .leading) {
                        Text(previous).hidden().accessibilityHidden(true)
                        Text(current).hidden().accessibilityHidden(true)
                        Text(current)
                            .contentTransition(previous == current || reduceMotion || !surfaceActive ? .identity : .opacity)
                    }
                case .number(let columns):
                    HStack(alignment: .firstTextBaseline, spacing: 0) {
                        ForEach(columns) { AnimatedNumberColumnView(column: $0, value: renderedValue) }
                    }
                }
            }
        }
        .monospacedDigit()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(renderedText))
        .onChange(of: text) { _, newText in
            let widths = AnimatedNumberLayout.updatedRunWidths(reservedRunWidths, previous: renderedText, current: newText)
            let nextSegments = AnimatedNumberLayout.makeSegments(previous: renderedText, current: newText, reservedRunWidths: widths)
            reservedRunWidths = widths
            let safeValue = value.isFinite ? value : 0
            GeraldineMotion.withLiveMetricCadence($lastAnimatedAt, reduceMotion: reduceMotion,
                                                  surfaceActive: surfaceActive, animation: animation) {
                renderedText = newText
                renderedValue = safeValue
                segments = nextSegments
            }
        }
    }
}

private struct AnimatedNumberColumnView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive

    let column: AnimatedNumberLayout.Column
    let value: Double

    var body: some View {
        ZStack {
            Text(column.sample).hidden().accessibilityHidden(true)
            if let character = column.current {
                Text(String(character))
                    .contentTransition(column.animates && !reduceMotion && surfaceActive
                                       ? .numericText(value: -value) : .identity)
            }
        }
    }
}

enum AnimatedNumberLayout {
    struct Segment: Identifiable {
        enum Kind {
            case literal(previous: String, current: String)
            case number([Column])
        }
        let id: Int
        let kind: Kind
    }

    struct Column: Identifiable {
        let id: Int
        let previous: Character?
        let current: Character?
        let sample: String

        var animates: Bool {
            guard previous != current, let previous, let current else { return false }
            return previous.isNumber && current.isNumber
        }
    }

    private struct Run {
        let isNumber: Bool
        let text: String
    }

    static func makeSegments(previous: String, current: String, reservedRunWidths: [Int: Int]) -> [Segment] {
        let previousRuns = runs(in: previous)
        let currentRuns = runs(in: current)
        guard previousRuns.count == currentRuns.count,
              zip(previousRuns, currentRuns).allSatisfy({ $0.isNumber == $1.isNumber }) else {
            return [Segment(id: 0, kind: .literal(previous: previous, current: current))]
        }
        return currentRuns.indices.map { index in
            let prev = previousRuns[index], curr = currentRuns[index]
            if curr.isNumber {
                return Segment(id: index, kind: .number(columns(previous: prev.text, current: curr.text,
                                                                reservedWidth: reservedRunWidths[index] ?? 0)))
            }
            return Segment(id: index, kind: .literal(previous: prev.text, current: curr.text))
        }
    }

    static func numberRunWidths(in text: String) -> [Int: Int] {
        Dictionary(uniqueKeysWithValues: runs(in: text).enumerated().compactMap { $1.isNumber ? ($0, $1.text.count) : nil })
    }

    static func updatedRunWidths(_ currentWidths: [Int: Int], previous: String, current: String) -> [Int: Int] {
        var updated = currentWidths
        for source in [previous, current] {
            for (index, width) in numberRunWidths(in: source) {
                updated[index] = max(updated[index] ?? 0, width)
            }
        }
        return updated
    }

    private static func runs(in text: String) -> [Run] {
        var result: [Run] = []
        var current = ""
        var currentIsNumber: Bool?
        for character in text {
            let isNumber = character.isNumber || character == "." || character == ","
            if let existing = currentIsNumber, existing != isNumber {
                result.append(Run(isNumber: existing, text: current))
                current = ""
            }
            current.append(character)
            currentIsNumber = isNumber
        }
        if let currentIsNumber { result.append(Run(isNumber: currentIsNumber, text: current)) }
        return result
    }

    private static func columns(previous: String, current: String, reservedWidth: Int) -> [Column] {
        let prevChars = Array(previous), currChars = Array(current)
        let count = max(max(prevChars.count, currChars.count), reservedWidth)
        let prevAligned = rightAligned(prevChars, count: count)
        let currAligned = rightAligned(currChars, count: count)
        return (0..<count).map { index in
            let ch = currAligned[index] ?? prevAligned[index] ?? "8"
            return Column(id: index - (count - 1), previous: prevAligned[index], current: currAligned[index],
                          sample: (ch == "." || ch == ",") ? String(ch) : "8")
        }
    }

    private static func rightAligned(_ characters: [Character], count: Int) -> [Character?] {
        Array(repeating: nil, count: max(0, count - characters.count)) + characters.map(Optional.some)
    }
}

// MARK: - Gauge ring, stat tile & linear stat bar

struct GaugeRing: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    @State private var revealed = false
    @State private var displayedValue: Double
    @State private var lastAnimatedAt: TimeInterval = 0

    var value: Double            // 0…1
    var lineWidth: CGFloat = 10
    var tint: Color
    var center: AnyView

    init(value: Double, lineWidth: CGFloat = 10, tint: Color, @ViewBuilder center: () -> some View) {
        self.value = value
        self.lineWidth = lineWidth
        self.tint = tint
        self.center = AnyView(center())
        _displayedValue = State(initialValue: value)
    }

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.06), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: revealed ? max(0.001, min(1, displayedValue)) : 0.001)
                .stroke(tint.gradient, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(-90))
            center
        }
        .onChange(of: value) { _, newValue in
            GeraldineMotion.withLiveMetricCadence($lastAnimatedAt, reduceMotion: reduceMotion, surfaceActive: surfaceActive) {
                displayedValue = newValue
            }
        }
        .onAppear {
            GeraldineMotion.perform(.emphasis, reduceMotion: reduceMotion || !surfaceActive) { revealed = true }
        }
    }
}

struct StatTile: View {
    var icon: String
    var title: String
    var value: String
    var valueAnimationValue: Double?
    var caption: String
    var captionAnimationValue: Double?
    var fraction: Double         // 0…1 for the ring
    var tint: Color
    var valueTint: Color = .primary

    var body: some View {
        VStack(spacing: 12) {
            HStack {
                Label(title, systemImage: icon).font(.rounded(13, .medium)).foregroundStyle(.secondary)
                Spacer()
            }
            GaugeRing(value: fraction, lineWidth: 8, tint: tint) {
                VStack(spacing: 1) {
                    metricText(value, animatedValue: valueAnimationValue)
                        .font(.rounded(22, .semibold)).foregroundStyle(valueTint)
                    metricText(caption, animatedValue: captionAnimationValue)
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .frame(width: 104, height: 104)
        }
        .frame(maxWidth: .infinity)
        .card(tier: .quiet)
    }

    @ViewBuilder private func metricText(_ text: String, animatedValue: Double?) -> some View {
        if let animatedValue { AnimatedNumberText(text, value: animatedValue) } else { Text(text) }
    }
}

struct StatBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive

    @State private var displayedFraction: Double?
    @State private var lastAnimatedAt: TimeInterval = 0

    var fraction: Double
    var tint: Color
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule().fill(tint.gradient)
                    .frame(width: max(0, min(1, displayedFraction ?? fraction)) * geo.size.width)
            }
        }
        .frame(height: height)
        .onChange(of: fraction) { _, newValue in
            GeraldineMotion.withLiveMetricCadence($lastAnimatedAt, reduceMotion: reduceMotion, surfaceActive: surfaceActive) {
                displayedFraction = newValue
            }
        }
    }
}

// MARK: - Icon badge & brand spinner

/// Soft, gradient-lit circular icon badge for empty, idle, error, and done states.
struct IconBadge: View {
    var icon: String
    var tint: Color
    var size: CGFloat = 96

    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [tint.opacity(0.22), tint.opacity(0.05)],
                                     center: UnitPoint(x: 0.38, y: 0.30),
                                     startRadius: size * 0.06, endRadius: size * 0.78))
            Circle().strokeBorder(tint.opacity(0.16), lineWidth: 1)
            Image(systemName: icon)
                .font(.system(size: size * 0.40, weight: .medium))
                .foregroundStyle(tint.gradient)
        }
        .frame(width: size, height: size)
    }
}

/// Rotating brand-tinted arc around a gently breathing icon; active only while visible.
struct BrandSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive

    var tint: Color
    var icon: String = "sparkles"
    var size: CGFloat = 72

    @State private var active = false

    private var lineWidth: CGFloat { max(4, size * 0.07) }

    var body: some View {
        ZStack {
            Circle().stroke(tint.opacity(0.14), lineWidth: lineWidth)
            Circle()
                .trim(from: 0, to: 0.34)
                .stroke(AngularGradient(colors: [tint.opacity(0), tint], center: .center),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                .rotationEffect(.degrees(active ? 360 : 0))
                .animation(active ? GeraldineMotion.spinner(reduceMotion: reduceMotion) : nil, value: active)
            Image(systemName: icon)
                .font(.system(size: size * 0.30, weight: .semibold))
                .foregroundStyle(tint.gradient)
                .scaleEffect(reduceMotion ? 1 : (active ? 1.04 : 0.94))
                .animation(active ? GeraldineMotion.breathing(reduceMotion: reduceMotion) : nil, value: active)
        }
        .frame(width: size, height: size)
        .onAppear { active = surfaceActive && !reduceMotion }
        .onDisappear { active = false }
        .onChange(of: reduceMotion) { _, _ in active = surfaceActive && !reduceMotion }
        .onChange(of: surfaceActive) { _, _ in active = surfaceActive && !reduceMotion }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Working")
    }
}

// MARK: - Buttons

/// Brand gradient capsule for primary calls to action.
struct BrandProminentButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ProminentButtonBody(configuration: configuration)
    }
}

private struct ProminentButtonBody: View {
    let configuration: ButtonStyleConfiguration
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .font(.rounded(14, .semibold))
            .padding(.horizontal, 18)
            .frame(minHeight: Theme.Layout.minimumHitArea)
            .foregroundStyle(.white)
            .background(Theme.brandGradient, in: Capsule())
            .shadow(
                color: Theme.accent.opacity(configuration.isPressed ? 0.14 : (isHovered ? 0.38 : 0.28)),
                radius: configuration.isPressed ? 3 : (isHovered ? 11 : 8),
                y: configuration.isPressed ? 1 : (isHovered ? 4 : 3)
            )
            .geraldineInteractiveChrome(
                in: Capsule(), isPressed: configuration.isPressed, isHovered: $isHovered,
                defaultBorder: Color.white.opacity(isHovered ? 0.24 : 0.14),
                liftOnHover: true, disabledOpacity: 0.46
            )
    }
}

/// Quiet tinted capsule for secondary actions.
struct SoftCapsuleButtonStyle: ButtonStyle {
    var tint: Color = Theme.accent
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        SoftButtonBody(configuration: configuration, tint: tint, compact: compact)
    }
}

private struct SoftButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let tint: Color
    var compact = false

    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        configuration.label
            .font(.rounded(compact ? 11 : 13, .semibold))
            .padding(.horizontal, compact ? 10 : 14)
            .frame(minWidth: Theme.Layout.minimumHitArea, minHeight: Theme.Layout.minimumHitArea)
            .foregroundStyle(isEnabled ? tint : Theme.disabledForeground(tint))
            .background(tint.opacity(configuration.isPressed ? 0.22 : (isHovered ? 0.16 : 0.10)), in: Capsule())
            .geraldineInteractiveChrome(
                in: Capsule(), isPressed: configuration.isPressed, isHovered: $isHovered,
                defaultBorder: tint.opacity(isHovered ? 0.30 : 0.20),
                liftOnHover: true, disabledOpacity: 0.82
            )
    }
}

struct QuietButtonStyle: ButtonStyle {
    var tint: Color = Theme.accent
    var compact = false

    func makeBody(configuration: Configuration) -> some View {
        QuietButtonBody(configuration: configuration, tint: tint, compact: compact)
    }
}

private struct QuietButtonBody: View {
    let configuration: ButtonStyleConfiguration
    let tint: Color
    var compact = false

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.isFocused) private var isFocused
    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        let highlighted = isHovered || isFocused
        configuration.label
            .font(.rounded(13, .medium))
            .padding(.horizontal, 10)
            .frame(minWidth: Theme.Layout.minimumHitArea,
                   minHeight: compact ? Theme.Layout.compactHitArea : Theme.Layout.minimumHitArea)
            .foregroundStyle(isEnabled ? (highlighted ? tint : Color.secondary) : Theme.disabledForeground(tint))
            .background(isEnabled && highlighted ? tint.opacity(0.09) : Color.clear, in: shape)
            .geraldineInteractiveChrome(
                in: shape, isPressed: configuration.isPressed, isHovered: $isHovered,
                defaultBorder: .clear, defaultBorderWidth: 2, disabledOpacity: 0.82
            )
    }
}

struct DestructiveButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SoftButtonBody(configuration: configuration, tint: Theme.bad)
    }
}

extension ButtonStyle where Self == SoftCapsuleButtonStyle {
    /// `.buttonStyle(.soft(tint))` — the quiet brand capsule in a module's tint.
    static func soft(_ tint: Color = Theme.accent, compact: Bool = false) -> SoftCapsuleButtonStyle {
        SoftCapsuleButtonStyle(tint: tint, compact: compact)
    }
}

extension ButtonStyle where Self == QuietButtonStyle {
    /// `compact` caps the control at `compactHitArea` for fixed-height widget rows.
    static func quiet(_ tint: Color = Theme.accent, compact: Bool = false) -> QuietButtonStyle {
        QuietButtonStyle(tint: tint, compact: compact)
    }
}

extension ButtonStyle where Self == DestructiveButtonStyle {
    static var geraldineDestructive: DestructiveButtonStyle { DestructiveButtonStyle() }
}

extension ButtonStyle where Self == ActionableCardButtonStyle {
    static func actionableCard(
        padding: CGFloat = 18,
        tier: CardTier = .raised,
        cornerRadius: CGFloat = Theme.Radius.card
    ) -> ActionableCardButtonStyle {
        ActionableCardButtonStyle(padding: padding, tier: tier, cornerRadius: cornerRadius)
    }
}

struct PrimaryButton: View {
    var title: String
    var icon: String?
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                if let icon { Image(systemName: icon) }
                Text(title)
            }
        }
        .buttonStyle(BrandProminentButtonStyle())
    }
}

// MARK: - Section header, cards, pills, banners, info rows & search bar

struct SectionHeader: View {
    var title: String
    var subtitle: String?
    init(_ title: String, subtitle: String? = nil) { self.title = title; self.subtitle = subtitle }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.xxs) {
            Text(title)
                .font(.rounded(11.5, .semibold))
                .tracking(1.2)
                .textCase(.uppercase)
                .foregroundStyle(.secondary)
            if let subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct SectionCard<Content: View>: View {
    let tier: CardTier
    let padding: CGFloat
    let cornerRadius: CGFloat
    let spacing: CGFloat
    @ViewBuilder let content: Content

    init(
        tier: CardTier = .raised,
        padding: CGFloat = Theme.Spacing.lg,
        cornerRadius: CGFloat = Theme.Radius.raised,
        spacing: CGFloat = Theme.Spacing.md,
        @ViewBuilder content: () -> Content
    ) {
        self.tier = tier
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .card(padding: padding, tier: tier, cornerRadius: cornerRadius)
    }
}

struct StatusPill: View {
    let title: String
    var icon: String? = nil
    let tint: Color
    var font: Font = .caption2.weight(.semibold)
    var horizontalPadding: CGFloat = 8
    var verticalPadding: CGFloat = 3
    var backgroundOpacity: Double = 0.12

    var body: some View {
        Group {
            if let icon { Label(title, systemImage: icon) } else { Text(title) }
        }
        .font(font)
        .foregroundStyle(tint)
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .background(tint.opacity(backgroundOpacity), in: Capsule())
    }
}

struct InlineBanner: View {
    let icon: String
    let message: String
    var tint: Color = .secondary
    var textColor: Color = .primary
    var font: Font = .caption.weight(.medium)
    var horizontalPadding: CGFloat = Theme.Spacing.sm
    var verticalPadding: CGFloat = Theme.Spacing.sm
    var cornerRadius: CGFloat = Theme.Radius.control
    var backgroundColor: Color? = nil

    var body: some View {
        HStack(spacing: Theme.Spacing.xs) {
            Image(systemName: icon)
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(tint)
            Text(message).font(font).foregroundStyle(textColor)
            Spacer(minLength: Theme.Spacing.xs)
        }
        .padding(.horizontal, horizontalPadding)
        .padding(.vertical, verticalPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(backgroundColor ?? tint.opacity(0.09),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityElement(children: .combine)
    }
}

struct LabeledInfoRow: View {
    let label: String
    let value: String
    var valueColor: Color = .primary
    var labelFont: Font? = nil
    var valueFont: Font? = nil
    var labelWidth: CGFloat? = nil
    var truncationMode: Text.TruncationMode? = nil

    var body: some View {
        HStack(alignment: labelWidth == nil ? .center : .firstTextBaseline, spacing: Theme.Spacing.sm) {
            Text(label)
                .font(labelFont)
                .foregroundStyle(.secondary)
                .frame(width: labelWidth, alignment: .leading)
            if labelWidth == nil { Spacer() }
            if let truncationMode {
                Text(value).font(valueFont).foregroundStyle(valueColor).lineLimit(1).truncationMode(truncationMode)
            } else {
                Text(value).font(valueFont).foregroundStyle(valueColor)
            }
        }
        .frame(maxWidth: labelWidth == nil ? nil : .infinity, alignment: .leading)
    }
}

struct SearchFieldBar: View {
    enum Style { case capsule, rounded }

    let placeholder: String
    @Binding var text: String
    var style: Style = .capsule

    var body: some View {
        HStack(spacing: style == .capsule ? 8 : 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(placeholder, text: $text).textFieldStyle(.plain)
        }
        .modifier(SearchFieldChrome(style: style))
    }
}

private struct SearchFieldChrome: ViewModifier {
    let style: SearchFieldBar.Style

    func body(content: Content) -> some View {
        switch style {
        case .capsule:
            content.padding(.horizontal, 12).padding(.vertical, 8)
                .adaptiveMaterialBackground(.ultraThin, in: Capsule())
        case .rounded:
            content.padding(Theme.Spacing.sm)
                .background(Theme.surfaceMuted,
                            in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
        }
    }
}

// MARK: - Empty / placeholder state

struct EmptyState: View {
    var icon: String
    var title: String
    var message: String
    var tint: Color = Theme.accent

    var body: some View {
        VStack(spacing: Theme.Spacing.md) {
            IconBadge(icon: icon, tint: tint, size: 76)
            Text(title).font(.geraldineTitle)
            Text(message)
                .font(.geraldineBody)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
