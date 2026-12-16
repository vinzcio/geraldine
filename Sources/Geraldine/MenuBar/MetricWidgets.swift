import SwiftUI

private struct WidgetCustomizationActiveKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var widgetCustomizationActive: Bool {
        get { self[WidgetCustomizationActiveKey.self] }
        set { self[WidgetCustomizationActiveKey.self] = newValue }
    }
}

/// Wraps a COW history array so snapshot structs get synthesized `Equatable`
/// with an O(1) buffer-pointer fast path before falling back to element equality.
private struct SampleSeries<Element: Equatable>: Equatable {
    let elements: [Element]

    init(_ elements: [Element] = []) { self.elements = elements }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.elements.count == rhs.elements.count else { return false }
        if lhs.elements.isEmpty { return true }
        let sameBuffer = lhs.elements.withUnsafeBufferPointer { l in
            rhs.elements.withUnsafeBufferPointer { r in l.baseAddress == r.baseAddress }
        }
        return sameBuffer || lhs.elements == rhs.elements
    }
}

private func continuousRect(_ radius: CGFloat) -> RoundedRectangle {
    RoundedRectangle(cornerRadius: radius, style: .continuous)
}

// MARK: - Grid geometry

/// One source of truth for the popover grid. Both the `Layout` that places tiles and the
/// drag logic that retargets them read frames from here, so they can never disagree about
/// where a tile settles.
enum WidgetGridMetrics {
    static let spacing: CGFloat = 8
    /// One grid unit: every small (1×1) and medium (2×1) tile is exactly this tall,
    /// so rows always line up with no ragged heights.
    static let unitHeight: CGFloat = 132
    /// Below this width the grid falls back to two columns (small = half row).
    static let compactBreakpoint: CGFloat = 520
    static let spaceName = "geraldine.widgetGrid"

    struct Entry {
        let id: String
        /// Logical columns on the wide grid: 1 (small), 2 (medium), or 4 (full width).
        let span: Int
        /// Consulted only for full-width tiles, which take the height their content needs.
        let naturalHeight: CGFloat
    }

    struct Slot {
        let id: String
        let frame: CGRect
    }

    static func columns(for width: CGFloat) -> Int { width >= compactBreakpoint ? 4 : 2 }

    /// Packs entries in order onto the grid — unit-height rows for small/medium tiles,
    /// natural height for full-width rows. Returns one slot per entry, in entry order.
    static func slots(for entries: [Entry], width: CGFloat) -> [Slot] {
        let columns = columns(for: width)
        let track = max(0, (width - spacing * CGFloat(columns - 1)) / CGFloat(columns))
        var slots: [Slot] = []
        slots.reserveCapacity(entries.count)
        var row: [(entry: Entry, start: Int, span: Int)] = []
        var used = 0
        var y: CGFloat = 0

        func flush() {
            guard !row.isEmpty else { return }
            var height = unitHeight
            for cell in row where cell.entry.span >= 4 { height = max(height, cell.entry.naturalHeight) }
            for cell in row {
                let x = CGFloat(cell.start) * (track + spacing)
                let cellWidth = track * CGFloat(cell.span) + spacing * CGFloat(cell.span - 1)
                slots.append(Slot(id: cell.entry.id, frame: CGRect(x: x, y: y, width: cellWidth, height: height)))
            }
            y += height + spacing
            row.removeAll(keepingCapacity: true)
            used = 0
        }

        for entry in entries {
            let span = columns == 4 ? min(entry.span, 4) : (entry.span == 1 ? 1 : 2)
            if used + span > columns { flush() }
            row.append((entry, used, span))
            used += span
            if used == columns { flush() }
        }
        flush()
        return slots
    }

    static func height(of slots: [Slot]) -> CGFloat {
        slots.reduce(0) { max($0, $1.frame.maxY) }
    }
}

private struct WidgetSpanKey: LayoutValueKey {
    static let defaultValue = 1
}

/// Places each widget at the frame `WidgetGridMetrics` computes for it. Subviews keep a
/// stable identity across reorders, so array mutations reflow with the driving animation.
struct WidgetPackingLayout: Layout {
    struct Cache {
        var measuredWidth: CGFloat?
        var packedWidth: CGFloat?
        var entries: [WidgetGridMetrics.Entry] = []
        var slots: [WidgetGridMetrics.Slot] = []
        var height: CGFloat = 0
    }

    func makeCache(subviews: Subviews) -> Cache { Cache() }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache.measuredWidth = nil
        cache.packedWidth = nil
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        let width = proposal.width ?? 292
        ensureSlots(width: width, subviews: subviews, cache: &cache)
        return CGSize(width: width, height: cache.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        ensureSlots(width: bounds.width, subviews: subviews, cache: &cache)
        for (subview, slot) in zip(subviews, cache.slots) {
            subview.place(at: CGPoint(x: bounds.minX + slot.frame.minX, y: bounds.minY + slot.frame.minY),
                          anchor: .topLeading,
                          proposal: ProposedViewSize(width: slot.frame.width, height: slot.frame.height))
        }
    }

    private func ensureSlots(width: CGFloat, subviews: Subviews, cache: inout Cache) {
        if cache.measuredWidth != width || cache.entries.count != subviews.count {
            cache.entries.removeAll(keepingCapacity: true)
            cache.entries.reserveCapacity(subviews.count)
            // Placement zips positionally, so the packing ids are unused here.
            for subview in subviews {
                let span = subview[WidgetSpanKey.self]
                let height = span >= 4
                    ? subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height
                    : WidgetGridMetrics.unitHeight
                cache.entries.append(WidgetGridMetrics.Entry(id: "", span: span, naturalHeight: height))
            }
            cache.measuredWidth = width
            cache.packedWidth = nil
        }
        if cache.packedWidth != width {
            cache.slots = WidgetGridMetrics.slots(for: cache.entries, width: width)
            cache.height = WidgetGridMetrics.height(of: cache.slots)
            cache.packedWidth = width
        }
    }
}

// MARK: - Grid

/// The popover's widget dashboard: observes `SystemMonitor` solely for `hasBattery` so
/// 1 Hz vitals ticks skip `WidgetPackingLayout`, `KeepAwakeWidget`, `CalendarWidget`,
/// and every `AIUsageWidget` tile.
struct WidgetGrid: View {
    @EnvironmentObject private var monitor: SystemMonitor
    var body: some View { WidgetGridContent(hasBattery: monitor.hasBattery).equatable() }
}

private struct WidgetGridContent: View, Equatable {
    private static let panelColumns = [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]

    let hasBattery: Bool
    @EnvironmentObject private var layout: WidgetLayoutStore
    @EnvironmentObject private var calendar: CalendarSettingsStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    @State private var customizing = false
    @StateObject private var drag = WidgetDragController()

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.hasBattery == rhs.hasBattery }

    var body: some View {
        let items = layout.visibleItems(hasBattery: hasBattery, calendarInPopover: calendar.appearsInPopover)
        VStack(spacing: 8) {
            customizationToolbar
            if customizing { customizationPanel }
            widgetRows(items)
        }
        .environment(\.widgetCustomizationActive, customizing)
        .environmentObject(drag)
        .onChange(of: hasBattery, initial: true) { _, battery in configureDragController(hasBattery: battery) }
        .onChange(of: reduceMotion, initial: true) { _, isReduced in drag.reduceMotion = isReduced }
        .onChange(of: customizing) { _, isCustomizing in if !isCustomizing { drag.finalizeIfNeeded() } }
        // The popover panel is orderOut-hidden, not torn down, so onDisappear never fires
        // on close — surfaceActive is the reliable "panel closed" signal. A DragGesture
        // cancelled that way calls neither onChanged nor onEnded.
        .onChange(of: surfaceActive) { _, isActive in if !isActive { drag.finalizeIfNeeded() } }
        // If the dragged tile itself vanishes (widget hidden from another window, battery
        // removed), its gesture dies without onEnded; clear the stuck drag.
        .onChange(of: items) { _, updated in
            if let active = drag.active, !updated.contains(where: { $0.kind == active.kind }) {
                drag.finalizeIfNeeded()
            }
        }
        .onDisappear { drag.finalizeIfNeeded() }
    }

    private func configureDragController(hasBattery: Bool) {
        drag.layout = layout
        // The stores are app-lifetime singletons; strong captures cannot cycle back
        // through the controller.
        let layout = layout
        let calendar = calendar
        drag.visibleItems = {
            layout.visibleItems(hasBattery: hasBattery, calendarInPopover: calendar.appearsInPopover)
        }
    }

    @ViewBuilder private func widget(for item: WidgetItem) -> some View {
        switch item.kind {
        case .metric(let metric):    MetricWidget(kind: metric, size: item.size)
        case .keepAwake:             KeepAwakeWidget(size: item.size)
        case .appearance:            AppearanceWidget(size: item.size)
        case .calendar:              CalendarWidget()
        case .aiUsage(let identity): AIUsageWidget(identity: identity, size: item.size)
        }
    }

    @ViewBuilder private func widgetRows(_ items: [WidgetItem]) -> some View {
        if items.isEmpty {
            HStack(spacing: 7) {
                Image(systemName: "square.grid.2x2")
                Text("No Widgets Selected")
                Spacer()
                Button("Reset", action: resetLayout).buttonStyle(.quiet(Theme.accent))
            }
            .font(.caption2.weight(.medium)).foregroundStyle(.secondary).padding(10)
            .background(.quaternary.opacity(0.4), in: continuousRect(Theme.Radius.badge))
        } else {
            WidgetPackingLayout {
                ForEach(items) { item in
                    widget(for: item)
                        .layoutValue(key: WidgetSpanKey.self, value: item.size.span)
                        .modifier(WidgetTileChrome(customizing: $customizing, item: item, hasBattery: hasBattery))
                }
            }
            // Scoped to the tiles only: the floating tile lives in the overlay ABOVE this
            // modifier so reorders never spring-animate its cursor-tracking position.
            .animation(GeraldineMotion.animation(.gentleSpring, reduceMotion: reduceMotion), value: items)
            .background(GeometryReader { proxy in
                Color.clear.onChange(of: proxy.size.width, initial: true) { _, width in drag.gridWidth = width }
            })
            .background(WidgetScrollViewProbe(controller: drag))
            .coordinateSpace(name: WidgetGridMetrics.spaceName)
            .overlay(alignment: .topLeading) {
                if let active = drag.active, let item = items.first(where: { $0.kind == active.kind }) {
                    FloatingWidgetTile(drag: drag, pointer: drag.pointer, item: item) { widget(for: $0) }
                }
            }
        }
    }

    private func resetLayout() {
        withAnimation(GeraldineMotion.animation(.gentleSpring, reduceMotion: reduceMotion)) { layout.reset() }
    }

    private var customizationToolbar: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(customizing ? "Edit Widgets" : "At a Glance")
                    .font(.rounded(13, .semibold)).foregroundStyle(.primary)
                Text(customizing
                     ? "Drag to reorder. Click the arrows or right-click to resize."
                     : "Live system signals and remaining coding usage. Drag a tile to rearrange.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if customizing {
                Button(action: resetLayout) {
                    Label("Reset", systemImage: "arrow.counterclockwise").font(.caption2.weight(.semibold))
                }
                .buttonStyle(.quiet(Theme.accent)).help("Reset widget layout")
            }
            Button {
                withAnimation(GeraldineMotion.animation(.standard, reduceMotion: reduceMotion)) { customizing.toggle() }
            } label: {
                HStack(spacing: 5) {
                    ContextualSymbol(inactive: "slider.horizontal.3", active: "checkmark", isActive: customizing,
                                     tint: customizing ? Theme.accent : Color(nsColor: .secondaryLabelColor), size: 11)
                    Text(customizing ? "Done" : "Edit")
                }
                .font(.caption2.weight(.semibold)).padding(.horizontal, 9)
                .frame(minHeight: Theme.Layout.minimumHitArea)
                .foregroundStyle(customizing ? Theme.accent : .secondary)
            }
            .buttonStyle(.geraldineSelection(Theme.accent, isSelected: customizing,
                                              cornerRadius: Theme.Radius.pill, showsSelectionRail: false))
            .help(customizing ? "Finish editing widgets" : "Edit menu bar widgets")
        }
    }

    private var customizationPanel: some View {
        let eligible = layout.items.filter {
            WidgetLayoutStore.isEligible($0.kind, hasBattery: hasBattery, calendarInPopover: calendar.appearsInPopover)
        }
        return LazyVGrid(columns: Self.panelColumns, spacing: 6) {
            ForEach(eligible) { item in
                let title = item.kind.title(hasBattery: hasBattery)
                Button {
                    withAnimation(GeraldineMotion.animation(.gentleSpring, reduceMotion: reduceMotion)) {
                        layout.setShown(item.kind, !item.isShown)
                    }
                } label: {
                    HStack(spacing: 5) {
                        ContextualSymbol(inactive: "plus.circle", active: "checkmark.circle.fill",
                                         isActive: item.isShown,
                                         tint: item.isShown ? Theme.accent : Color(nsColor: .secondaryLabelColor),
                                         size: 12)
                        Text(title).lineLimit(1).minimumScaleFactor(0.75)
                        Spacer(minLength: 0)
                    }
                    .font(.caption2.weight(.semibold)).padding(.horizontal, 8)
                    .frame(minHeight: Theme.Layout.minimumHitArea)
                }
                .buttonStyle(.geraldineSelection(Theme.accent, isSelected: item.isShown,
                                                  cornerRadius: Theme.Radius.badge))
                .help(item.isShown ? "Hide \(title)" : "Show \(title)")
            }
        }
        .padding(6)
        .background(Color.primary.opacity(0.035), in: continuousRect(Theme.Radius.badge))
    }
}

// MARK: - Tile chrome (edit mode, drag, resize)

/// Everything a tile gains from living in the grid: frame reporting, edit-mode chrome
/// (inert content + resize badge), the reorder drag gesture, keyboard reordering, a
/// context menu for size and placement, and the hole appearance while its floating
/// copy is being dragged.
private struct WidgetTileChrome: ViewModifier {
    @EnvironmentObject private var layout: WidgetLayoutStore
    @EnvironmentObject private var calendar: CalendarSettingsStore
    @EnvironmentObject private var drag: WidgetDragController
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// Reflected out to the grid so the context menu can enter and leave edit mode.
    @Binding var customizing: Bool
    let item: WidgetItem
    let hasBattery: Bool
    /// Resets the moment the system kills the gesture without `onEnded` (popover
    /// closing, view re-identification) — the controller's cleanup safety net.
    @GestureState private var gestureAlive = false

    private var tileTitle: String { item.kind.title(hasBattery: hasBattery) }

    func body(content: Content) -> some View {
        let isHole = drag.active?.kind == item.kind
        let shape = continuousRect(Theme.Radius.control)
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(!customizing)
            .opacity(isHole ? 0 : 1)
            .overlay {
                if isHole { shape.fill(Theme.surfaceMuted).overlay(shape.strokeBorder(Theme.separator, lineWidth: 1)) }
            }
            .overlay(alignment: .topTrailing) {
                if customizing && !isHole && item.kind.canResize { resizeBadge }
            }
            .background {
                GeometryReader { proxy in
                    let frame = proxy.frame(in: .named(WidgetGridMetrics.spaceName))
                    Color.clear.onChange(of: frame, initial: true) { _, newFrame in
                        drag.liveFrames[item.kind] = newFrame
                        if !drag.isDragging { drag.settledHeights[item.kind] = newFrame.height }
                    }
                }
            }
            .contentShape(Rectangle())
            // Direct drag everywhere: 10 pt of travel picks the tile up (clicks and
            // deeper controls stay untouched); edit mode tightens the threshold since
            // tile content is inert there.
            .gesture(
                DragGesture(minimumDistance: customizing ? 4 : 10,
                            coordinateSpace: .named(WidgetGridMetrics.spaceName))
                    .updating($gestureAlive) { _, state, _ in state = true }
                    .onChanged { drag.dragChanged(item.kind, value: $0) }
                    .onEnded { drag.dragEnded(item.kind, value: $0) },
                including: .all
            )
            .onChange(of: gestureAlive) { _, alive in if !alive { drag.gestureStateDidReset(item.kind) } }
            .grabHandCursor(active: customizing && !drag.isDragging)
            .contextMenu { contextMenuItems }
            .focusable(customizing)
            .contentShape(.focusEffect, shape)
            .onMoveCommand { direction in
                guard customizing else { return }
                switch direction {
                case .left, .up: move(by: -1)
                case .right, .down: move(by: 1)
                @unknown default: break
                }
            }
            .accessibilityElement(children: customizing ? .ignore : .contain)
            .accessibilityLabel(customizing ? "\(tileTitle) widget, \(item.size.label)" : "")
            .accessibilityHint(customizing ? "Use actions to move or resize." : "")
            .accessibilityActions {
                if customizing {
                    Button("Move Earlier") { move(by: -1) }
                    Button("Move Later") { move(by: 1) }
                    if item.kind.canResize {
                        Button("Resize to \(item.size.next.label)") { animate { layout.cycleSize(item.kind) } }
                    }
                    Button("Hide Widget") { animate { layout.setShown(item.kind, false) } }
                }
            }
    }

    @ViewBuilder private var contextMenuItems: some View {
        let items = visibleItems
        let index = items.firstIndex { $0.kind == item.kind }
        if item.kind.canResize {
            Picker("Size", selection: Binding(
                get: { item.size },
                set: { size in animate { layout.setSize(item.kind, size) } }
            )) {
                ForEach(WidgetSize.allCases, id: \.self) { Text($0.label).tag($0) }
            }
            .pickerStyle(.inline)
        }
        Divider()
        Button("Move Earlier") { move(by: -1) }.disabled(index == 0)
        Button("Move Later") { move(by: 1) }.disabled(index == items.count - 1)
        if item.kind.metric != nil, index != 0 {
            // The first metric drives the live status item; surfacing the existing
            // move-to-top behavior makes that discoverable.
            Button("Show in Menu Bar") { animate { layout.moveToFront(item.kind) } }
        }
        Divider()
        Button("Hide Widget") { animate { layout.setShown(item.kind, false) } }
        Button(customizing ? "Done Editing" : "Edit Widgets…") {
            withAnimation(GeraldineMotion.animation(.standard, reduceMotion: reduceMotion)) { customizing.toggle() }
        }
    }

    private var resizeBadge: some View {
        Button { animate { layout.cycleSize(item.kind) } } label: {
            Image(systemName: item.size == .large
                  ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 9, weight: .semibold)).foregroundStyle(Theme.accent)
                .frame(width: 22, height: 22)
                .background(Theme.accent.opacity(0.14), in: Circle())
                .overlay(Circle().strokeBorder(Theme.accent.opacity(0.30), lineWidth: 1))
        }
        .buttonStyle(.quiet(Theme.accent)).minimumHitArea()
        .help("Resize to \(item.size.next.label)")
        .accessibilityLabel("Resize \(tileTitle) to \(item.size.next.label)")
        .transition(.opacity.combined(with: .scale(scale: GeraldineMotion.iconSwapScale)))
    }

    private func animate(_ change: () -> Void) {
        withAnimation(GeraldineMotion.animation(.gentleSpring, reduceMotion: reduceMotion), change)
    }

    private var visibleItems: [WidgetItem] {
        layout.visibleItems(hasBattery: hasBattery, calendarInPopover: calendar.appearsInPopover)
    }

    /// Swap with the visible neighbor one step earlier (-1) or later (+1).
    private func move(by offset: Int) {
        let order = visibleItems.map(\.kind)
        guard let index = order.firstIndex(of: item.kind), order.indices.contains(index + offset) else { return }
        let neighbor = order[index + offset]
        animate {
            if offset < 0 { layout.move(item.kind, before: neighbor) }
            else { layout.move(neighbor, before: item.kind) }
        }
        let updated = visibleItems.map(\.kind)
        if let pos = updated.firstIndex(of: item.kind) {
            AccessibilityNotification.Announcement("\(tileTitle) widget moved to position \(pos + 1) of \(updated.count)").post()
        }
    }
}

/// The lifted copy of a dragged widget: follows the cursor 1:1, scales up with a shadow
/// on pickup, and springs into the hole on release — scale and shadow decay with the
/// same settle transaction, so the tile visibly "lands" rather than snapping flat at
/// mouse-up. Observes the pointer object directly so 120 Hz cursor updates re-render
/// only this view, and carries no implicit animation — the lift and settle
/// transactions drive all motion.
private struct FloatingWidgetTile<Content: View>: View {
    @ObservedObject var drag: WidgetDragController
    @ObservedObject var pointer: WidgetDragPointer
    let item: WidgetItem
    @ViewBuilder let content: (WidgetItem) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lifted = false

    var body: some View {
        if let active = drag.active {
            let raised = lifted && !drag.isSettling
            content(item)
                .frame(width: active.size.width, height: active.size.height)
                .scaleEffect(raised && !reduceMotion ? 1.05 : 1)
                .shadow(color: .black.opacity(raised ? 0.26 : 0.10), radius: raised ? 16 : 8, y: raised ? 9 : 4)
                .position(x: pointer.location.x - active.grabOffset.width,
                          y: pointer.location.y - active.grabOffset.height)
                .allowsHitTesting(false)
                .onAppear {
                    if reduceMotion { lifted = true }
                    else { withAnimation(.spring(duration: 0.24, bounce: 0.24)) { lifted = true } }
                }
        }
    }
}

// MARK: - Network rate unit slider & shared tile chrome

private struct NetworkRateUnitSlider: View {
    let unit: NetworkRateUnit
    let isCompact: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let trackWidth: CGFloat = isCompact ? 58 : 64
        let segWidth = (trackWidth - 4) / 2
        ZStack(alignment: .leading) {
            Capsule().fill(Color.primary.opacity(0.075))
            Capsule().fill(Theme.accent2)
                .frame(width: segWidth, height: 20)
                .offset(x: 2 + (unit == .bitsPerSecond ? segWidth : 0))
                .shadow(color: Theme.accent2.opacity(0.22), radius: 3, y: 1)
            HStack(spacing: 0) {
                ForEach([NetworkRateUnit.bytesPerSecond, .bitsPerSecond], id: \.self) { candidate in
                    Text(candidate.compactLabel)
                        .font(.system(size: 9, weight: unit == candidate ? .semibold : .medium).monospaced())
                        .foregroundStyle(unit == candidate ? Theme.canvas : Color.secondary)
                        .frame(width: segWidth, height: 24)
                }
            }
            .padding(.horizontal, 2)
        }
        .frame(width: trackWidth, height: 24).contentShape(Capsule())
        .animation(GeraldineMotion.animation(.quick, reduceMotion: reduceMotion), value: unit)
    }
}

private struct NetworkRateUnitSliderButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isFocused) private var isFocused

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay { Capsule().strokeBorder(isFocused ? Theme.focusRing : .clear, lineWidth: 2) }
            .minimumHitArea()
            .scaleEffect(configuration.isPressed && !reduceMotion ? GeraldineMotion.pressScale : 1)
            .brightness(configuration.isPressed ? -0.04 : 0)
            .contentShape(Capsule()).focusEffectDisabled()
            .animation(GeraldineMotion.animation(.quick, reduceMotion: reduceMotion), value: configuration.isPressed)
            .pointingHandCursor()
    }
}

extension View {
    func metricTileFrame(customizationActive: Bool) -> some View {
        let shape = continuousRect(Theme.Radius.control)
        return frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .padding(10)
            .background(.quaternary.opacity(0.4), in: shape)
            .overlay(shape.strokeBorder(customizationActive ? Theme.accent.opacity(0.24) : .clear, lineWidth: 1))
    }
}

@ViewBuilder
private func metricCaption<Tint: ShapeStyle>(_ text: String, animationValue: Double? = nil,
                                             tint: Tint = .secondary) -> some View {
    Group {
        if let animationValue { AnimatedNumberText(text, value: animationValue) }
        else { Text(text) }
    }
    .font(.caption2).foregroundStyle(tint).lineLimit(1)
}

private func metricActionButton(_ title: String, busy: Bool = false, action: @escaping () -> Void) -> some View {
    Button(action: action) {
        HStack(spacing: 3) {
            if busy { ProgressView().controlSize(.mini) }
            Text(busy ? "Working…" : title).font(.caption2.weight(.semibold))
        }
        .foregroundStyle(Theme.accent)
    }
    .buttonStyle(.quiet(Theme.accent, compact: true)).disabled(busy)
}

private func metricFooterRow<Tint: ShapeStyle>(_ label: String, animationValue: Double? = nil,
                                               tint: Tint = .secondary, minSpacing: CGFloat? = nil,
                                               actionTitle: String, busy: Bool = false,
                                               action: @escaping () -> Void) -> some View {
    HStack {
        metricCaption(label, animationValue: animationValue, tint: tint)
        Spacer(minLength: minSpacing)
        metricActionButton(actionTitle, busy: busy, action: action)
    }
}

// MARK: - Widget entry point

/// One resizable, draggable metric tile. Small = compact readout; medium = adds a chart
/// or summary at the shared unit height; large = full-width with a taller chart.
/// Splits network and standard metrics so standard tiles never subscribe to `NetworkMonitor`.
struct MetricWidget: View {
    let kind: MetricKind
    let size: WidgetSize

    var body: some View {
        if kind == .network { NetworkMetricObserver(size: size) }
        else { StandardMetricObserver(kind: kind, size: size) }
    }
}

// MARK: - Standard metrics

private struct GPUDeviceSnapshot: Identifiable, Equatable {
    let id: UInt64
    let displayName: String
    let state: GPUDeviceHistory.State
    let activity: Double?
    let samples: SampleSeries<MetricSample>

    init(_ device: GPUDeviceHistory) {
        id = device.id
        displayName = device.displayName
        state = device.state
        activity = device.activity
        samples = SampleSeries(device.samples)
    }
}

private struct StandardMetricSnapshot: Equatable {
    enum Payload: Equatable {
        case temperature(available: Bool, cpu: Double, history: SampleSeries<MetricSample>, end: TimeInterval)
        case cpu(usage: Double, history: SampleSeries<MetricSample>, end: TimeInterval)
        case memory(used: Double, total: Double, fraction: Double, freeing: Bool,
                    history: SampleSeries<MetricSample>, end: TimeInterval)
        case storage(used: Double, total: Double, fraction: Double)
        case gpu(selectedID: UInt64?, devices: [GPUDeviceSnapshot], end: TimeInterval)
        case battery(level: Double?, onAC: Bool, charging: Bool, full: Bool, draining: Bool,
                     toEmpty: Int?, toFull: Int?, health: Double?,
                     history: SampleSeries<MetricSample>, chartTime: TimeInterval)
    }

    let kind: MetricKind
    let size: WidgetSize
    let hasBattery: Bool
    let customizationActive: Bool
    let payload: Payload

    @MainActor
    init(kind: MetricKind, size: WidgetSize, monitor: SystemMonitor,
         customizationActive: Bool, freeing: Bool) {
        self.kind = kind
        self.size = size
        hasBattery = monitor.hasBattery
        self.customizationActive = customizationActive
        let rawNow = (monitor.lastRefreshAt ?? Date()).timeIntervalSinceReferenceDate
        switch kind {
        case .temperature:
            let history = monitor.thermalHistory
            payload = .temperature(available: monitor.thermal.available, cpu: monitor.thermal.cpu,
                                   history: SampleSeries(history),
                                   end: history.isEmpty ? 0 : max(rawNow, history.last?.timestamp ?? 0))
        case .cpu:
            let history = monitor.cpuHistory
            payload = .cpu(usage: monitor.cpuUsage, history: SampleSeries(history),
                           end: history.isEmpty ? 0 : rawNow)
        case .memory:
            let history = monitor.memHistory
            payload = .memory(used: monitor.memoryUsed, total: monitor.memoryTotal,
                              fraction: monitor.memoryFraction, freeing: freeing,
                              history: SampleSeries(history), end: history.isEmpty ? 0 : rawNow)
        case .storage, .network:
            payload = .storage(used: monitor.diskUsed, total: monitor.diskTotal, fraction: monitor.diskFraction)
        case .gpu:
            let devices = monitor.gpuHistory.devices.map(GPUDeviceSnapshot.init)
            let last = devices.reduce(0.0) { max($0, $1.samples.elements.last?.timestamp ?? 0) }
            payload = .gpu(selectedID: monitor.gpuHistory.selectedDeviceID, devices: devices,
                           end: last > 0 ? max(rawNow, last) : 0)
        case .battery:
            let history = monitor.batteryHistory
            // Bucket chart time to whole minutes so unchanged 1 Hz ticks never copy
            // the 720-sample battery history inside `batteryHistoryIncludingCurrent`.
            let bucket = max(floor(rawNow / 60) * 60, history.last?.timestamp ?? 0)
            payload = .battery(level: monitor.batteryLevel, onAC: monitor.batteryOnAC,
                               charging: monitor.batteryCharging, full: monitor.batteryFull,
                               draining: monitor.batteryDraining, toEmpty: monitor.batteryMinutesToEmpty,
                               toFull: monitor.batteryMinutesToFull, health: monitor.batteryHealth,
                               history: SampleSeries(history), chartTime: bucket)
        }
    }
}

private struct StandardMetricObserver: View {
    let kind: MetricKind
    let size: WidgetSize
    @EnvironmentObject private var state: AppState
    @EnvironmentObject private var monitor: SystemMonitor
    @Environment(\.widgetCustomizationActive) private var customizationActive
    @State private var freeing = false

    var body: some View {
        StandardMetricContent(
            snapshot: StandardMetricSnapshot(kind: kind, size: size, monitor: monitor,
                                             customizationActive: customizationActive, freeing: freeing),
            monitor: monitor,
            open: { state.open($0) },
            freeMemory: freeMemory
        )
        .equatable()
    }

    private func freeMemory() {
        guard !freeing else { return }
        freeing = true
        Task {
            _ = await MemoryActions.freeUpRAM()
            monitor.refresh()
            freeing = false
        }
    }
}

private struct StandardMetricContent: View, Equatable {
    let snapshot: StandardMetricSnapshot
    /// Un-observed reference for action callbacks and on-demand battery endpoint assembly.
    let monitor: SystemMonitor
    let open: (Module) -> Void
    let freeMemory: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.snapshot == rhs.snapshot }

    private var size: WidgetSize { snapshot.size }
    private var isSmall: Bool { size == .small }

    private var selectedGPU: GPUDeviceSnapshot? {
        guard case let .gpu(selectedID, devices, _) = snapshot.payload else { return nil }
        return devices.first { $0.id == selectedID }
    }

    private var isMultiGPULarge: Bool {
        guard size == .large, case let .gpu(_, devices, _) = snapshot.payload else { return false }
        return devices.count > 1
    }

    var body: some View {
        let colors = displayColors
        VStack(alignment: .leading, spacing: isSmall ? 6 : 8) {
            HStack(spacing: 5) {
                Image(systemName: snapshot.kind.icon(hasBattery: snapshot.hasBattery))
                    .font(.caption).foregroundStyle(colors.tint)
                Text(snapshot.kind.title(hasBattery: snapshot.hasBattery))
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 4)
                // Hidden while editing so the value never sits under the resize badge.
                if !isSmall && !snapshot.customizationActive && !isMultiGPULarge {
                    animatedValueText(size: 15, weight: .semibold).foregroundStyle(colors.chart)
                }
            }
            if isSmall { smallBody(chartTint: colors.chart) } else { expandedBody(chartTint: colors.chart) }
        }
        .metricTileFrame(customizationActive: snapshot.customizationActive)
    }

    /// Small = the hero value plus a micro-trend: live metrics get a compact sparkline,
    /// while storage keeps its capacity bar because its short-term history is flat.
    @ViewBuilder private func smallBody(chartTint: Color) -> some View {
        animatedValueText(size: 16, weight: .semibold).foregroundStyle(chartTint)
        switch snapshot.payload {
        case .battery:
            batteryChart(window: MetricChartStyle.smallWindow, maxPoints: MetricChartStyle.smallMaxPoints)
                .frame(height: 28)
        case .storage(_, _, let fraction):
            StatBar(fraction: fraction, tint: chartTint, height: 6)
        default:
            chart.frame(height: 28)
        }
        Spacer(minLength: 0)
        smallFooter(chartTint: chartTint).frame(height: Theme.Layout.compactHitArea)
    }

    /// Medium fills the shared unit height with a flexible chart; large (full width) gets
    /// a taller fixed chart and takes the height it needs. Fixed-height footers keep charts aligned.
    @ViewBuilder private func expandedBody(chartTint: Color) -> some View {
        switch snapshot.payload {
        case let .storage(used, total, fraction):
            VStack(alignment: .leading, spacing: size == .large ? 12 : 8) {
                StatBar(fraction: fraction, tint: chartTint, height: size == .large ? 10 : 8)
                if size == .large {
                    HStack(alignment: .top, spacing: 24) {
                        storageStat("Used", value: used, tint: chartTint)
                        storageStat("Free", value: max(0, total - used), tint: .primary)
                        storageStat("Capacity", value: total, tint: .secondary)
                        Spacer(minLength: 0)
                    }
                } else {
                    HStack(spacing: 16) {
                        metricCaption("\(Fmt.size(used)) Used", animationValue: used, tint: chartTint)
                        Spacer(minLength: 4)
                        metricCaption("\(Fmt.percent(fraction)) Full", animationValue: fraction * 100, tint: chartTint)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        case let .gpu(_, devices, end) where size == .large && devices.count > 1:
            ForEach(devices) { device in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        metricCaption(device.displayName)
                        Spacer()
                        if let activity = device.activity {
                            AnimatedNumberText(Fmt.percent(activity), value: activity * 100)
                                .font(.rounded(15, .semibold)).monospacedDigit()
                                .foregroundStyle(MetricPresentationPolicy.usageChartColor(activity))
                        } else {
                            metricCaption(device.state.rawValue)
                        }
                    }
                    gpuGraph(device, end: end).frame(height: 148)
                }
            }
        default:
            if size == .large { chart.frame(height: 148) } else { chart.frame(maxHeight: .infinity) }
        }
        largeFooter(chartTint: chartTint).frame(height: Theme.Layout.compactHitArea)
    }

    private func storageStat<Tint: ShapeStyle>(_ label: String, value: Double, tint: Tint) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            AnimatedNumberText(Fmt.size(value), value: value)
                .font(.rounded(15, .semibold)).monospacedDigit().foregroundStyle(tint)
        }
    }

    @ViewBuilder private var chart: some View {
        switch snapshot.payload {
        case let .temperature(available, _, history, end):
            sparkGraph(history.elements, end: end,
                       tint: available ? MetricChartStyle.chartColor(for: .temperature) : .secondary,
                       gradient: Thermal.gradient, domain: Thermal.chartDomain,
                       sampleColor: available ? Thermal.chartColor : nil, showsLatestEndpoint: available)
        case let .cpu(_, history, end):
            sparkGraph(history.elements, end: end, tint: MetricChartStyle.chartColor(for: .cpu),
                       gradient: MetricChartStyle.gradient(for: .cpu),
                       sampleColor: MetricPresentationPolicy.usageChartColor)
        case let .memory(_, _, _, _, history, end):
            sparkGraph(history.elements, end: end, tint: MetricChartStyle.chartColor(for: .memory),
                       gradient: MetricChartStyle.gradient(for: .memory),
                       sampleColor: MetricPresentationPolicy.usageChartColor)
        case .battery:
            batteryChart(window: MetricChartStyle.expandedWindow, maxPoints: MetricChartStyle.expandedMaxPoints)
        case let .gpu(_, _, end):
            if let device = selectedGPU {
                gpuGraph(device, end: end)
            } else {
                Text("Unavailable").font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        case .storage:
            EmptyView()
        }
    }

    private func sparkGraph(_ samples: [MetricSample], window: TimeInterval = SystemMonitor.liveHistoryWindow,
                            end: TimeInterval, tint: Color, gradient: MetricGradientSpec?,
                            domain: ClosedRange<Double> = MetricChartStyle.normalizedDomain,
                            sampleColor: ((Double) -> Color)? = nil, showsLatestEndpoint: Bool = true,
                            gapThreshold: TimeInterval = SystemMonitor.chartSampleGapThreshold,
                            maxPoints: Int = 300, inspectionFormatter: ((Double) -> String)? = nil,
                            inspectionLabel: String = "Metric history") -> some View {
        TimelineSparkGraph(samples: samples, window: window, now: Date(timeIntervalSinceReferenceDate: end),
                           tint: tint, gradient: gradient, domain: domain, sampleColor: sampleColor,
                           showsLatestEndpoint: showsLatestEndpoint, gapThreshold: gapThreshold,
                           maximumPointCount: maxPoints, inspectionValueFormatter: inspectionFormatter,
                           inspectionAccessibilityLabel: inspectionLabel)
    }

    @ViewBuilder private func gpuGraph(_ device: GPUDeviceSnapshot, end: TimeInterval) -> some View {
        if device.samples.elements.isEmpty && device.state != .available {
            Text("No activity history").font(.caption2).foregroundStyle(.secondary)
        } else {
            sparkGraph(device.samples.elements, end: end,
                       tint: device.activity.map(MetricPresentationPolicy.usageChartColor) ?? .secondary,
                       gradient: MetricChartStyle.gradient(for: .gpu),
                       sampleColor: MetricPresentationPolicy.usageChartColor,
                       showsLatestEndpoint: device.state == .available,
                       inspectionFormatter: { Fmt.percent($0) },
                       inspectionLabel: "\(device.displayName) GPU activity history")
                .id(device.id)
        }
    }

    @ViewBuilder private func batteryChart(window: TimeInterval, maxPoints: Int) -> some View {
        if case let .battery(level, _, _, _, _, _, _, _, _, chartTime) = snapshot.payload {
            let samples = monitor.batteryHistoryIncludingCurrent(at: Date(timeIntervalSinceReferenceDate: chartTime))
            sparkGraph(samples, window: window, end: chartTime,
                       tint: MetricChartStyle.chartColor(for: .battery),
                       gradient: MetricChartStyle.gradient(for: .battery),
                       sampleColor: { MetricPresentationPolicy.batteryChartColor(level: $0) },
                       showsLatestEndpoint: level != nil,
                       gapThreshold: MetricChartStyle.gapThreshold(window: window, maximumPointCount: maxPoints),
                       maxPoints: maxPoints)
        }
    }

    @ViewBuilder private func smallFooter(chartTint: Color) -> some View {
        switch snapshot.payload {
        case let .temperature(available, _, _, _):
            metricCaption(available ? "CPU" : "Unavailable")
        case .cpu:
            metricFooterRow("In Use", minSpacing: 4, actionTitle: "Details") { open(.activity) }
        case let .memory(_, _, _, freeing, _, _):
            metricFooterRow("In Use", minSpacing: 4, actionTitle: "Free Up", busy: freeing, action: freeMemory)
        case let .storage(_, _, fraction):
            metricFooterRow("\(Fmt.percent(fraction)) Used", animationValue: fraction * 100,
                            tint: chartTint, minSpacing: 4, actionTitle: "Review") { open(.storage) }
        case .battery:
            metricCaption(batteryCaption.text, animationValue: batteryCaption.animation)
        case let .gpu(selectedID, devices, _):
            gpuFooter(selectedID: selectedID, devices: devices)
        }
    }

    @ViewBuilder private func largeFooter(chartTint: Color) -> some View {
        switch snapshot.payload {
        case let .gpu(selectedID, devices, _):
            gpuFooter(selectedID: selectedID, devices: devices)
        case let .temperature(available, _, history, _):
            let stats = Self.temperatureStats(history.elements)
            HStack {
                metricCaption("Low \(tempString(stats?.low, available: available))", animationValue: stats?.low,
                              tint: stats.map { Thermal.chartColor($0.low) } ?? .secondary)
                if size == .large, let avg = stats?.average {
                    Spacer()
                    metricCaption("Avg \(tempString(avg, available: available))", animationValue: avg,
                                  tint: Thermal.chartColor(avg))
                }
                Spacer()
                metricCaption("High \(tempString(stats?.high, available: available))", animationValue: stats?.high,
                              tint: stats.map { Thermal.chartColor($0.high) } ?? .secondary)
            }
        case .cpu:
            metricFooterRow("Live Usage", actionTitle: "Activity") { open(.activity) }
        case let .memory(used, total, _, freeing, _, _):
            metricFooterRow("\(Fmt.size(used)) of \(Fmt.size(total))", animationValue: used,
                            tint: chartTint, actionTitle: "Free Up", busy: freeing, action: freeMemory)
        case let .storage(_, total, fraction):
            if size == .large {
                metricFooterRow("\(Fmt.percent(fraction)) Full", animationValue: fraction * 100,
                                tint: chartTint, actionTitle: "Open Storage") { open(.storage) }
            } else {
                metricFooterRow("\(Fmt.size(total)) Total", animationValue: total,
                                actionTitle: "Open Storage") { open(.storage) }
            }
        case let .battery(_, _, _, _, _, _, _, health, _, _):
            HStack {
                metricCaption(batteryCaption.text, animationValue: batteryCaption.animation)
                Spacer()
                if let health {
                    metricCaption("Health \(Fmt.percent(health))", animationValue: health * 100,
                                  tint: Theme.Chart.batteryHealth(health))
                }
            }
        }
    }

    private func gpuFooter(selectedID: UInt64?, devices: [GPUDeviceSnapshot]) -> some View {
        let selected = devices.first { $0.id == selectedID }
        return HStack {
            if devices.count > 1 || selected == nil {
                Menu {
                    ForEach(devices) { device in
                        Button { monitor.selectGPUDevice(device.id) } label: {
                            if selectedID == device.id { Label(device.displayName, systemImage: "checkmark") }
                            else { Text(device.displayName) }
                        }
                    }
                } label: {
                    Text(selected?.displayName ?? "Choose GPU").font(.caption2).lineLimit(1)
                }
                .menuStyle(.borderlessButton)
                .help("Select the GPU shown in compact widgets and the menu bar.")
                .disabled(devices.isEmpty)
            } else {
                metricCaption(selected?.displayName ?? "Unavailable")
            }
            Spacer(minLength: 4)
            metricActionButton(isSmall ? "Details" : "Activity") { open(.activity) }
        }
    }

    private static func temperatureStats(_ samples: [MetricSample]) -> (low: Double, high: Double, average: Double)? {
        guard let first = samples.first else { return nil }
        var low = first.value
        var high = first.value
        var sum = first.value
        for sample in samples.dropFirst() {
            if sample.value < low { low = sample.value }
            if sample.value > high { high = sample.value }
            sum += sample.value
        }
        return (low, high, sum / Double(samples.count))
    }

    private func tempString(_ value: Double?, available: Bool) -> String {
        guard let value, available else { return "—" }
        return "\(Int(value.rounded()))°"
    }

    private var displayColors: (tint: Color, chart: Color) {
        switch snapshot.payload {
        case let .temperature(available, cpu, _, _):
            available ? (Thermal.readoutColor(cpu), Thermal.chartColor(cpu)) : (.secondary, .secondary)
        case .gpu:
            (selectedGPU?.activity.map(MetricPresentationPolicy.usageReadoutColor) ?? .secondary,
             selectedGPU?.activity.map(MetricPresentationPolicy.usageChartColor) ?? .secondary)
        case let .cpu(usage, _, _):
            (MetricPresentationPolicy.usageReadoutColor(usage), Theme.Chart.status(for: usage))
        case let .memory(_, _, fraction, _, _, _), let .storage(_, _, fraction):
            (MetricPresentationPolicy.usageReadoutColor(fraction), Theme.Chart.status(for: fraction))
        case let .battery(level, _, _, _, _, _, _, _, _, _):
            (MetricPresentationPolicy.batteryReadoutColor(level: level), Theme.Chart.batteryLevel(level))
        }
    }

    @ViewBuilder private func animatedValueText(size: CGFloat, weight: Font.Weight) -> some View {
        let (text, anim): (String, Double?) = switch snapshot.payload {
        case let .temperature(available, cpu, _, _):
            (available ? "\(Int(cpu.rounded()))°C" : "—", available ? cpu : nil)
        case .gpu:
            (selectedGPU?.activity.map(Fmt.percent) ?? selectedGPU?.state.rawValue ?? "Unavailable",
             selectedGPU?.activity.map { $0 * 100 })
        case let .cpu(usage, _, _):               (Fmt.percent(usage), usage * 100)
        case let .memory(_, _, fraction, _, _, _): (Fmt.percent(fraction), fraction * 100)
        case let .storage(used, total, _):
            ("\(Fmt.size(max(0, total - used))) Free", max(0, total - used))
        case let .battery(level, _, _, _, _, _, _, _, _, _):
            (level.map(Fmt.percent) ?? (snapshot.hasBattery ? "—" : "AC"), level.map { $0 * 100 })
        }
        Group {
            if let anim { AnimatedNumberText(text, value: anim) } else { Text(text) }
        }
        .font(.rounded(size, weight)).monospacedDigit()
    }

    private var batteryCaption: (text: String, animation: Double?) {
        guard case let .battery(level, onAC, charging, full, draining, toEmpty, toFull, _, _, _) = snapshot.payload else {
            return ("", nil)
        }
        // Desktop / no battery.
        guard level != nil else { return (snapshot.hasBattery ? "Level Unavailable" : "Plugged In", nil) }
        // Unplugged — running on the battery.
        guard onAC else {
            return (toEmpty.map { "On Battery · \(BatteryInfo.durationString($0)) Left" } ?? "On Battery",
                    toEmpty.map(Double.init))
        }
        // Plugged in, but the adapter can't keep up so the battery is still draining.
        if draining { return ("On Battery · Adapter Can't Keep Up", nil) }
        // Plugged in, on wall power.
        if full { return ("Plugged In · Fully Charged", nil) }
        if charging {
            return (toFull.map { "Plugged In · \(BatteryInfo.durationString($0)) To Full" } ?? "Plugged In · Charging",
                    toFull.map(Double.init))
        }
        // On wall power, deliberately holding the charge to protect the battery.
        return ("Plugged In · Optimized Charging", nil)
    }
}

// MARK: - Network metric

private struct NetworkMetricSnapshot: Equatable {
    let size: WidgetSize
    let customizationActive: Bool
    let rateUnit: NetworkRateUnit
    let online: Bool
    let connection: NetworkMonitor.Connection
    let ssid: String?
    let canShowName: Bool
    let nameAccess: NetworkMonitor.NameAccess
    let signalFraction: Double?
    let security: NetworkMonitor.Security
    let linkRateMbps: Double?
    let speedTest: NetworkMonitor.SpeedTest
    let netDown: Double
    let netUp: Double
    let history: SampleSeries<NetworkSample>
    let timelineEnd: TimeInterval
}

private struct NetworkMetricObserver: View {
    let size: WidgetSize
    @EnvironmentObject private var monitor: SystemMonitor
    @EnvironmentObject private var network: NetworkMonitor
    @Environment(\.widgetCustomizationActive) private var customizationActive
    @AppStorage("networkRateUnit") private var networkRateUnitRawValue = NetworkRateUnit.bytesPerSecond.rawValue

    var body: some View {
        let rateUnit = NetworkRateUnit(rawValue: networkRateUnitRawValue) ?? .bytesPerSecond
        let history = size == .small ? [] : monitor.networkHistory
        let rawNow = (monitor.lastRefreshAt ?? Date()).timeIntervalSinceReferenceDate
        NetworkMetricContent(
            snapshot: NetworkMetricSnapshot(
                size: size, customizationActive: customizationActive, rateUnit: rateUnit,
                online: network.online, connection: network.connection, ssid: network.ssid,
                canShowName: network.canShowName, nameAccess: network.nameAccess,
                signalFraction: network.signalFraction, security: network.security,
                linkRateMbps: network.linkRateMbps, speedTest: network.speedTest,
                netDown: monitor.netDown, netUp: monitor.netUp, history: SampleSeries(history),
                timelineEnd: (size == .small || !network.online || history.isEmpty) ? 0 : rawNow
            ),
            network: network,
            setRateUnit: { networkRateUnitRawValue = $0.rawValue }
        )
        .equatable()
    }
}

private struct NetworkMetricContent: View, Equatable {
    let snapshot: NetworkMetricSnapshot
    /// Un-observed reference for action callbacks only.
    let network: NetworkMonitor
    let setRateUnit: (NetworkRateUnit) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.snapshot == rhs.snapshot }

    private var chartNow: Date { Date(timeIntervalSinceReferenceDate: snapshot.timelineEnd) }

    var body: some View {
        VStack(alignment: .leading, spacing: snapshot.size == .large ? 8 : 6) {
            if snapshot.size == .small {
                // Small = the network's name and the live rates, stacked so long SSIDs and
                // wide values never fight for one row. The unit toggle lives in medium+.
                header
                networkName(size: 15)
                Spacer(minLength: 0)
                if snapshot.online {
                    VStack(alignment: .leading, spacing: 3) {
                        rate("arrow.down", snapshot.netDown, Theme.Chart.blue)
                        rate("arrow.up", snapshot.netUp, Theme.Chart.mint)
                    }
                } else {
                    offlineState
                }
            } else {
                // Header + name/toggle/security rows shared by medium and large so cycling never jumps.
                header
                HStack(alignment: .firstTextBaseline) {
                    networkName(size: 16)
                    Spacer()
                    rateUnitToggle
                    if snapshot.connection == .wifi {
                        let strong = snapshot.security.strong
                        HStack(spacing: 3) {
                            Image(systemName: strong ? "lock.fill" : "lock.open.fill")
                            Text(snapshot.security.label)
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(strong ? Theme.good : Theme.warn)
                    }
                }
                if !snapshot.online {
                    offlineState.frame(maxWidth: .infinity,
                                       minHeight: snapshot.size == .large ? 104 : nil,
                                       maxHeight: snapshot.size == .medium ? .infinity : nil)
                } else if snapshot.size == .medium {
                    NetworkTimelineGraph(samples: snapshot.history.elements,
                                         window: SystemMonitor.liveHistoryWindow, now: chartNow,
                                         downTint: Theme.Chart.blue, upTint: Theme.Chart.mint,
                                         rateUnit: snapshot.rateUnit)
                        .frame(maxHeight: .infinity)
                    HStack(spacing: 8) {
                        rate("arrow.down", snapshot.netDown, Theme.Chart.blue)
                        rate("arrow.up", snapshot.netUp, Theme.Chart.mint)
                        Spacer(minLength: 6)
                        speedControl
                    }
                    .frame(height: Theme.Layout.compactHitArea)
                } else {
                    let stats = NetworkThroughputStats(samples: snapshot.history.elements,
                                                       currentDown: snapshot.netDown,
                                                       currentUp: snapshot.netUp)
                    NetworkTrafficChart(samples: snapshot.history.elements, stats: stats,
                                        chartHeight: 104, rateUnit: snapshot.rateUnit, now: chartNow) {
                        VStack(alignment: .trailing, spacing: 4) {
                            if let link = snapshot.linkRateMbps {
                                metricCaption("\(Int(link.rounded())) Mbps Link", animationValue: link)
                            }
                            speedControl
                        }
                        .frame(width: 132, alignment: .trailing)
                    }
                }
            }
        }
        .metricTileFrame(customizationActive: snapshot.customizationActive)
    }

    private var offlineState: some View {
        Label("Offline", systemImage: "wifi.slash").font(.caption.weight(.medium)).foregroundStyle(.secondary)
    }

    private var header: some View {
        HStack(spacing: 5) {
            Image(systemName: snapshot.connection.icon).font(.caption)
                .foregroundStyle(snapshot.online ? Theme.accent2 : Theme.warn)
            Text(snapshot.connection.label).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
            Spacer(minLength: 4)
            // Hidden while editing so the glyph never sits under the resize badge.
            if !snapshot.customizationActive {
                if snapshot.connection == .wifi, let f = snapshot.signalFraction {
                    Image(systemName: "wifi", variableValue: f)
                        .font(.caption).foregroundStyle(Theme.status(for: 1 - f))
                        .help("Signal \(Int((f * 100).rounded()))%")
                } else if snapshot.connection == .offline {
                    Image(systemName: "wifi.slash").font(.caption).foregroundStyle(Theme.warn)
                }
            }
        }
    }

    private var rateUnitToggle: some View {
        let isBits = Binding(
            get: { snapshot.rateUnit == .bitsPerSecond },
            set: { bits in
                withAnimation(GeraldineMotion.animation(.quick, reduceMotion: reduceMotion)) {
                    setRateUnit(bits ? .bitsPerSecond : .bytesPerSecond)
                }
            }
        )
        return Button { isBits.wrappedValue.toggle() } label: {
            NetworkRateUnitSlider(unit: snapshot.rateUnit, isCompact: snapshot.size == .small)
        }
        .buttonStyle(NetworkRateUnitSliderButtonStyle())
        .help("Show network rates in \(snapshot.rateUnit.toggled.accessibilityLabel)")
        .accessibilityRepresentation {
            Toggle("Network rate unit", isOn: isBits)
                .accessibilityValue(snapshot.rateUnit.accessibilityLabel)
                .accessibilityHint("Switch between bytes and bits per second")
        }
    }

    /// The headline name: the Wi-Fi SSID when macOS will give it to us, otherwise a
    /// state that isn't a redundant "Wi-Fi" — including a tap to reveal a hidden name.
    @ViewBuilder private func networkName(size: CGFloat) -> some View {
        if let ssid = snapshot.ssid, !ssid.isEmpty {
            Text(ssid).font(.rounded(size, .semibold)).lineLimit(1).truncationMode(.middle)
        } else if snapshot.connection == .wifi, !snapshot.canShowName {
            let denied = snapshot.nameAccess == .denied
            Button { network.requestNameAccessAndOpenSettings() } label: {
                Text(denied ? "Open Location" : "Allow Location")
                    .font(.rounded(size, .semibold)).foregroundStyle(Theme.accent2)
            }
            .buttonStyle(.quiet(Theme.accent2, compact: true))
            .help(denied ? "Open Location Services to show the Wi-Fi network name"
                  : "Allow Location so macOS reveals the Wi-Fi network name")
        } else if !snapshot.online {
            Text("Not Connected").font(.rounded(size, .semibold)).foregroundStyle(.secondary).lineLimit(1)
        } else {
            Text(snapshot.connection.label).font(.rounded(size, .semibold)).lineLimit(1)
        }
    }

    /// One compact rate style for the small and medium tiles so the pair always fits beside the speed control.
    private func rate(_ icon: String, _ value: Double, _ tint: Color) -> some View {
        let animationValue = value.isFinite ? max(0, value) : 0
        return HStack(spacing: 2) {
            Image(systemName: icon).font(.caption2.weight(.bold)).foregroundStyle(tint).frame(width: 8)
            AnimatedNumberText(Fmt.compactRate(value, unit: snapshot.rateUnit),
                               value: snapshot.rateUnit.displayValue(for: animationValue))
                .font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(tint)
                .lineLimit(1).minimumScaleFactor(0.82).frame(width: 48, alignment: .leading)
        }
        .fixedSize(horizontal: true, vertical: false).layoutPriority(2)
        .help(Fmt.rate(value, unit: snapshot.rateUnit))
    }

    private func speedTestButton(@ViewBuilder label: () -> some View) -> some View {
        let disclosure = NetworkSpeedTestDisclosure.current.text
        return Button(action: { network.runSpeedTest() }, label: label)
            .buttonStyle(.quiet(Theme.accent, compact: true))
            .help(disclosure).accessibilityHint(disclosure)
    }

    private var speedControl: some View {
        let phaseKey: String = switch (snapshot.online, snapshot.speedTest) {
        case (false, _):                 "offline"
        case (true, .idle):              "idle"
        case (true, .running(.download)): "download"
        case (true, .running(.upload)):   "upload"
        case (true, .done):              "done"
        case (true, .failed):            "failed"
        }
        return WorkflowPhaseHost(phase: phaseKey) {
            Group {
                if !snapshot.online {
                    Label("Offline", systemImage: "wifi.slash").foregroundStyle(Theme.warn)
                } else {
                    switch snapshot.speedTest {
                    case .idle:
                        speedTestButton { Label("Test Speed", systemImage: "gauge.with.dots.needle.67percent") }
                    case .running(let phase):
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            ContextualSymbol(inactive: "arrow.down", active: "arrow.up",
                                             isActive: phase == .upload,
                                             tint: phase == .upload ? Theme.accent : Theme.accent2, size: 10)
                            Text(phase == .download ? "Downloading" : "Uploading").foregroundStyle(.secondary)
                        }
                    case .done(let down, let up):
                        speedTestButton {
                            HStack(spacing: 5) {
                                AnimatedNumberText("↓\(speedString(down))", value: down).foregroundStyle(Theme.Chart.blue)
                                AnimatedNumberText("↑\(speedString(up))", value: up).foregroundStyle(Theme.Chart.mint)
                                Text("Mbps").foregroundStyle(.secondary)
                            }
                        }
                    case .failed:
                        speedTestButton { Label("Retry Test", systemImage: "exclamationmark.arrow.circlepath") }
                    }
                }
            }
            .font(.system(size: 10.5, weight: .semibold).monospacedDigit()).lineLimit(1)
            .frame(width: 132, height: Theme.Layout.compactHitArea, alignment: .trailing)
        }
        .animation(GeraldineMotion.animation(.standard, reduceMotion: reduceMotion), value: phaseKey)
    }

    private func speedString(_ mbps: Double) -> String {
        mbps >= 100 ? "\(Int(mbps.rounded()))" : String(format: "%.1f", mbps)
    }
}
