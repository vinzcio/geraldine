import SwiftUI

struct BatteryView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    @StateObject private var vm = BatteryViewModel()
    @State private var range: HistoryRange = .day
    @State private var monitorHasBattery: Bool?

    private var tint: Color { Module.battery.tint }
    private var hasInternalBattery: Bool { (monitorHasBattery ?? state.monitor.hasBattery) || vm.detail.hasBattery }
    private var adapterLabel: String? {
        if let name = vm.detail.adapterName, !name.isEmpty { return name }
        return vm.detail.adapterWatts.map { "\($0)W Power Adapter" }
    }

    var body: some View {
        ModulePage(
            module: .battery,
            title: hasInternalBattery ? nil : "Power",
            subtitle: hasInternalBattery ? nil : "AC power status for \(state.hardware.displayName)",
            systemImage: hasInternalBattery ? nil : "powerplug",
            headerStyle: .data,
            widthRole: .fluid
        ) {
            if !hasInternalBattery {
                PowerStatusHeroCard(tint: tint, adapterLabel: adapterLabel)
                consumersCard(title: "Power Consumers", subtitle: "Apps using the most energy")
            } else {
                BatteryHeroCard(detail: vm.detail, tint: tint, adapterLabel: adapterLabel)
                BatteryHistoryCard(vm: vm, range: $range, tint: tint)
                consumersCard(title: "Battery Consumers", subtitle: "Apps using the most energy")
                healthCard
            }
        }
        .background(BatteryMonitorBridge(vm: vm, surfaceActive: surfaceActive, monitorHasBattery: $monitorHasBattery))
        .onAppear { if surfaceActive { vm.start() } }
        .onDisappear { vm.stop() }
        .onChange(of: surfaceActive) { _, isActive in isActive ? vm.start() : vm.stop() }
    }

    private func consumersCard(title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionHeader(title, subtitle: subtitle)
                Spacer()
                if vm.sampling && vm.consumers.isEmpty { ProgressView().controlSize(.small) }
            }
            let maxImpact = max(vm.consumers.map(\.impact).max() ?? 1, 1)
            VStack(spacing: 0) {
                if vm.consumers.isEmpty {
                    Text(vm.sampling ? "Measuring Energy Use…" : "No significant energy use right now.")
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 10)
                } else {
                    ForEach(Array(vm.consumers.enumerated()), id: \.element.id) { idx, c in
                        HStack(spacing: 12) {
                            ProcessIconPlate(pid: Int32(c.pid), tint: tint)
                            Text(c.name).lineLimit(1)
                            Spacer(minLength: 12)
                            StatBar(fraction: c.impact / maxImpact, tint: Theme.Chart.green, height: 6).frame(width: 90)
                            AnimatedNumberText(String(format: "%.1f", c.impact), value: c.impact)
                                .font(.callout.monospacedDigit()).foregroundStyle(Theme.Chart.green)
                                .frame(width: 42, alignment: .trailing)
                        }
                        .padding(.vertical, Theme.Spacing.xs)
                        if idx < vm.consumers.count - 1 { Divider() }
                    }
                }
            }
            .card(tier: .base)
        }
    }

    private var healthCard: some View {
        let d = vm.detail
        let conditionColor: Color = d.condition.map { $0 == "Normal" ? Theme.good : Theme.warn } ?? .primary
        return SectionCard(padding: 18) {
            SectionHeader("Battery Health")
            HStack(spacing: 20) {
                GaugeRing(value: d.healthFraction ?? 0, tint: Theme.Chart.batteryHealth(d.healthFraction)) {
                    VStack(spacing: 1) {
                        Text(d.maxCapacityPercent.map { "\($0)%" } ?? "—")
                            .font(.rounded(22, .bold))
                            .foregroundStyle(MetricPresentationPolicy.batteryHealthReadoutColor(d.healthFraction))
                        Text("Capacity").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .frame(width: 104, height: 104)

                VStack(alignment: .leading, spacing: Theme.Spacing.xs) {
                    LabeledInfoRow(label: "Condition", value: d.condition ?? "Unknown", valueColor: conditionColor,
                                   labelFont: .callout, valueFont: .rounded(15, .semibold))
                    LabeledInfoRow(label: "Cycle Count", value: d.cycleCount.map(String.init) ?? "—",
                                   labelFont: .callout, valueFont: .rounded(15, .semibold))
                    if let t = d.temperatureC {
                        LabeledInfoRow(label: "Temperature", value: "\(String(format: "%.1f", t))°C",
                                       valueColor: .secondary, labelFont: .callout, valueFont: .rounded(15, .semibold))
                    }
                }
                Spacer()
            }

            Divider()

            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                GridItem(.flexible(), alignment: .leading)], spacing: 12) {
                if let cur = d.currentMaxCapacity { cell("Current Capacity", "\(cur) mAh") }
                if let des = d.designCapacity { cell("Design Capacity", "\(des) mAh") }
                if let v = d.voltageV { cell("Voltage", "\(String(format: "%.2f", v)) V") }
                if let adapter = adapterLabel, d.adapterConnected { cell("Power Adapter", adapter) }
            }
        }
    }

    private func cell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.rounded(16, .semibold)).lineLimit(1).minimumScaleFactor(0.7)
        }
    }
}

// MARK: - Narrowed 1 Hz monitor leaves

private struct BatteryMonitorBridge: View {
    @EnvironmentObject private var monitor: SystemMonitor
    @ObservedObject var vm: BatteryViewModel
    let surfaceActive: Bool
    @Binding var monitorHasBattery: Bool?

    var body: some View {
        Color.clear
            .onAppear {
                monitorHasBattery = monitor.hasBattery
                if surfaceActive { recordCurrent() }
            }
            .onChange(of: monitor.hasBattery) { _, hasBattery in
                if monitorHasBattery != hasBattery { monitorHasBattery = hasBattery }
            }
            .onChange(of: surfaceActive) { _, isActive in
                if isActive { recordCurrent() }
            }
            .onChange(of: monitor.batteryHistory.last?.timestamp) { _, _ in
                guard surfaceActive, let sample = monitor.batteryHistory.last else { return }
                vm.recordLiveReading(level: sample.value, onAC: monitor.batteryOnAC, at: sample.date)
            }
            .onChange(of: monitor.batteryOnAC) { _, _ in
                if surfaceActive { recordCurrent() }
            }
    }

    private func recordCurrent() {
        guard let level = monitor.batteryLevel else { return }
        vm.recordLiveReading(level: level, onAC: monitor.batteryOnAC)
    }
}

private struct BatteryHeroCard: View {
    @EnvironmentObject private var monitor: SystemMonitor
    let detail: BatteryDetail
    let tint: Color
    let adapterLabel: String?

    private var level: Double { monitor.batteryLevel ?? 0 }
    private var chargeTint: Color { MetricPresentationPolicy.batteryReadoutColor(level: monitor.batteryLevel) }

    var body: some View {
        HStack(spacing: 18) {
            BatteryGlyph(level: level, charging: monitor.batteryCharging, tint: chargeTint)
            VStack(alignment: .leading, spacing: 4) {
                AnimatedNumberText(monitor.batteryLevel.map(Fmt.percent) ?? "—", value: level * 100)
                    .font(.rounded(40, .bold))
                    .foregroundStyle(chargeTint)
                Text(statusText).font(.callout).foregroundStyle(.secondary)
                if detail.adapterConnected, let adapter = adapterLabel {
                    StatusPill(title: adapter, icon: "powerplug.fill", tint: tint,
                               font: .caption.weight(.medium), horizontalPadding: 10, verticalPadding: 4,
                               backgroundOpacity: 0.14)
                        .padding(.top, 2)
                }
            }
            Spacer()
        }
        .card(tier: .tinted(chargeTint), cornerRadius: Theme.Radius.hero)
    }

    private var statusText: String {
        let charging = monitor.batteryCharging
        if detail.fullyCharged || (charging && level >= 0.995) { return "Fully Charged" }
        if charging {
            return detail.minutesToFull.map { "Charging · \(BatteryInfo.durationString($0)) To Full" } ?? "Charging"
        }
        if detail.externalConnected { return "Plugged In · Optimized Charging" }
        return detail.minutesToEmpty.map { "On Battery · \(BatteryInfo.durationString($0)) Left" } ?? "On Battery"
    }
}

private struct PowerStatusHeroCard: View {
    @EnvironmentObject private var monitor: SystemMonitor
    let tint: Color
    let adapterLabel: String?

    var body: some View {
        HStack(spacing: 18) {
            IconBadge(icon: "powerplug.fill", tint: tint, size: 78)
            VStack(alignment: .leading, spacing: 5) {
                Text("Plugged In").font(.rounded(32, .bold))
                Text(adapterLabel ?? "Running On AC Power").font(.callout).foregroundStyle(.secondary)
                if monitor.loadAverage > 0 {
                    AnimatedNumberText("System Load \(String(format: "%.2f", monitor.loadAverage))",
                                       value: monitor.loadAverage)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 10).padding(.vertical, 4)
                        .background(tint.opacity(0.14), in: Capsule())
                        .foregroundStyle(tint)
                        .padding(.top, 2)
                }
            }
            Spacer()
        }
        .card(tier: .tinted(tint), cornerRadius: Theme.Radius.hero)
    }
}

private struct BatteryHistoryCard: View {
    @EnvironmentObject private var monitor: SystemMonitor
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var vm: BatteryViewModel
    @Binding var range: HistoryRange
    let tint: Color

    var body: some View {
        SectionCard(padding: 18, spacing: 12) {
            HStack {
                SectionHeader("Battery Level",
                              subtitle: "Charge over \(range == .day ? "the last 24 hours" : "the last 10 days")")
                Picker("", selection: $range) {
                    ForEach(HistoryRange.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 230)
            }

            if !vm.loadedHistory {
                placeholder { BrandSpinner(tint: tint, icon: "battery.100", size: 48) }
            } else if vm.chartHistory.isEmpty && monitor.batteryLevel == nil {
                placeholder { Text("No battery history available yet.").font(.callout).foregroundStyle(.secondary) }
            } else {
                ChargeHistoryChart(samples: vm.chartHistory, range: range, tint: Theme.Chart.green,
                                   currentLevel: monitor.batteryLevel, currentOnAC: monitor.batteryOnAC,
                                   anchorDate: ChargeHistoryChart.quantizedAnchor())
                    .equatable()
                    .frame(height: 168)
                    .id(range)
                    .transition(GeraldineMotion.stateTransition(reduceMotion: reduceMotion))
                HStack(spacing: 16) {
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 3).fill(Theme.Chart.green.opacity(0.18)).frame(width: 12, height: 12)
                        Text("Charging / Plugged In")
                    }
                    HStack(spacing: 5) {
                        RoundedRectangle(cornerRadius: 3)
                            .fill(LinearGradient(gradient: MetricPresentationPolicy.batteryChargeGradient.swiftUI,
                                                 startPoint: .top, endPoint: .bottom))
                            .frame(width: 12, height: 12)
                        Text("Battery Level")
                    }
                    Spacer()
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .animation(GeraldineMotion.animation(.standard, reduceMotion: reduceMotion), value: range)
    }

    private func placeholder<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ZStack { content() }.frame(maxWidth: .infinity).frame(height: 168)
    }
}

// MARK: - Battery glyph

struct BatteryGlyph: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var level: Double
    var charging: Bool
    var tint: Color

    @State private var plugHaloProgress: CGFloat = 1

    private let bodyWidth: CGFloat = 62
    private let bodyHeight: CGFloat = 30

    var body: some View {
        HStack(spacing: 2) {
            ZStack {
                Capsule()
                    .stroke(tint.opacity((1 - plugHaloProgress) * 0.46), lineWidth: 2)
                    .frame(width: bodyWidth + 16, height: bodyHeight + 16)
                    .scaleEffect(0.90 + (0.38 * plugHaloProgress))
                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.35), lineWidth: 2)
                    .frame(width: bodyWidth, height: bodyHeight)
                HStack(spacing: 0) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(tint.gradient)
                        .frame(width: max(4, (bodyWidth - 8) * min(1, max(0, level))), height: bodyHeight - 8)
                        .animation(GeraldineMotion.animation(.emphasis, reduceMotion: reduceMotion), value: level)
                    Spacer(minLength: 0)
                }
                .frame(width: bodyWidth - 8, height: bodyHeight - 8)
                if charging {
                    ContextualSymbol(inactive: "bolt", active: "bolt.fill", isActive: true, tint: .white, size: 14)
                        .shadow(color: .black.opacity(0.25), radius: 1)
                }
            }
            Capsule().fill(Color.primary.opacity(0.35)).frame(width: 3, height: 11)
        }
        .onChange(of: charging) { oldValue, newValue in
            guard !oldValue, newValue, !reduceMotion else { return }
            plugHaloProgress = 0
            GeraldineMotion.perform(.emphasis, reduceMotion: false) { plugHaloProgress = 1 }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(charging ? "Battery charging" : "Battery")
        .accessibilityValue(Fmt.percent(level))
    }
}

// MARK: - Charge history chart

enum BatteryHistoryRenderPolicy {
    /// Keep area fill only for continuous visible history so gaps never read as drops to 0%.
    static func showsAreaFill<Sample>(for segments: [[Sample]]) -> Bool {
        segments.count == 1 && (segments.first?.count ?? 0) >= 2
    }
}

/// Charge level over time with shaded AC intervals behind the level curve.
/// Equatable on quantized 60 s `anchorDate` so 1 Hz monitor ticks skip ~59/60 Canvas redraws.
struct ChargeHistoryChart: View, Equatable {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    @FocusState private var accessibilityFocused: Bool
    @State private var endpointReveal: CGFloat = 0
    @State private var inspectionLocation: CGPoint?
    @State private var accessibilityIndex: Int?

    var samples: [ChargeSample]
    var range: HistoryRange
    var tint: Color
    var currentLevel: Double?
    var currentOnAC: Bool
    var anchorDate: Date = Self.quantizedAnchor()

    static func quantizedAnchor(for date: Date = Date()) -> Date {
        Date(timeIntervalSinceReferenceDate: floor(date.timeIntervalSinceReferenceDate / 60) * 60)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.samples == rhs.samples && lhs.range == rhs.range && lhs.tint == rhs.tint
            && lhs.currentLevel == rhs.currentLevel && lhs.currentOnAC == rhs.currentOnAC
            && lhs.anchorDate == rhs.anchorDate
    }

    private var effectiveEnd: Date { max(anchorDate, samples.last?.date ?? anchorDate) }

    var body: some View {
        let end = effectiveEnd
        let start = end.addingTimeInterval(-range.seconds)
        let segments = plotSegments(start: start, end: end)
        let visibleSamples = segments.flatMap { $0 }
        ZStack {
            Canvas { ctx, size in
                let plotW = max(1, size.width - 36)
                let plotH = max(1, size.height - 18)
                let span = max(1, end.timeIntervalSince(start))
                let showsAreaFill = BatteryHistoryRenderPolicy.showsAreaFill(for: segments)
                func x(_ date: Date) -> CGFloat { CGFloat(min(max(date.timeIntervalSince(start) / span, 0), 1)) * plotW }
                func y(_ level: Double) -> CGFloat { (1 - CGFloat(min(max(level, 0), 1))) * plotH }

                let lowChargeY = y(0.20)
                ctx.fill(Path(CGRect(x: 0, y: lowChargeY, width: plotW, height: plotH - lowChargeY)),
                         with: .color(Theme.Chart.red.opacity(0.035)))

                for frac in [0.0, 0.5, 1.0] {
                    let gy = y(frac)
                    var grid = Path()
                    grid.move(to: CGPoint(x: 0, y: gy))
                    grid.addLine(to: CGPoint(x: plotW, y: gy))
                    ctx.stroke(grid, with: .color(.primary.opacity(0.10)), lineWidth: 1)
                    ctx.draw(Text("\(Int(frac * 100))%").font(.system(size: 10)).foregroundStyle(.secondary),
                             at: CGPoint(x: plotW + 6, y: gy), anchor: .leading)
                }

                for points in segments where points.count >= 2 {
                    for i in 0..<(points.count - 1) where points[i].onAC {
                        let rect = CGRect(x: x(points[i].date), y: 0,
                                          width: max(0.5, x(points[i + 1].date) - x(points[i].date)), height: plotH)
                        ctx.fill(Path(rect), with: .color(tint.opacity(0.16)))
                    }
                    if showsAreaFill {
                        var area = Path()
                        area.move(to: CGPoint(x: x(points[0].date), y: plotH))
                        for point in points { area.addLine(to: CGPoint(x: x(point.date), y: y(point.level))) }
                        area.addLine(to: CGPoint(x: x(points[points.count - 1].date), y: plotH))
                        area.closeSubpath()
                        ctx.fill(area, with: .linearGradient(Self.areaFillGradient,
                                                             startPoint: .zero, endPoint: CGPoint(x: 0, y: plotH)))
                    }
                    var line = Path()
                    for (index, point) in points.enumerated() {
                        let p = CGPoint(x: x(point.date), y: y(point.level))
                        index == 0 ? line.move(to: p) : line.addLine(to: p)
                    }
                    ctx.stroke(line,
                               with: .linearGradient(MetricPresentationPolicy.batteryChargeGradient.swiftUI,
                                                     startPoint: .zero, endPoint: CGPoint(x: 0, y: plotH)),
                               style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }

                for points in segments where points.count == 1 {
                    let p = CGPoint(x: x(points[0].date), y: y(points[0].level))
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - 2, y: p.y - 2, width: 4, height: 4)),
                             with: .color(MetricPresentationPolicy.batteryChartColor(level: points[0].level)))
                }

                if currentLevel != nil, let last = segments.last?.last, endpointReveal > 0 {
                    let p = CGPoint(x: x(last.date), y: y(last.level))
                    let color = MetricPresentationPolicy.batteryChartColor(level: last.level)
                    let halo = 7 * endpointReveal, dot = 3 * endpointReveal
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - halo, y: p.y - halo, width: halo * 2, height: halo * 2)),
                             with: .color(color.opacity(0.18 * Double(endpointReveal))))
                    ctx.fill(Path(ellipseIn: CGRect(x: p.x - dot, y: p.y - dot, width: dot * 2, height: dot * 2)),
                             with: .color(color))
                }

                for tick in axisTicks(start: start, end: end) {
                    ctx.draw(Text(tick.label).font(.system(size: 10)).foregroundStyle(.secondary),
                             at: CGPoint(x: x(tick.date), y: size.height - 7), anchor: .center)
                }
            }

            GeometryReader { proxy in
                if let inspection = displayedInspection(size: proxy.size, samples: visibleSamples, start: start) {
                    let color = MetricPresentationPolicy.batteryChartColor(level: inspection.sample.level)
                    let badgeShape = RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                    Path { path in
                        path.move(to: CGPoint(x: inspection.point.x, y: 0))
                        path.addLine(to: CGPoint(x: inspection.point.x, y: max(0, proxy.size.height - 18)))
                    }
                    .stroke(Theme.focusRing.opacity(0.46), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                    Circle().fill(color).frame(width: 8, height: 8).position(inspection.point)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(Fmt.percent(inspection.sample.level))
                            .font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(color)
                        Text(inspection.sample.onAC ? "Plugged in" : "On battery").font(.caption2).foregroundStyle(.secondary)
                        Text(inspection.sample.date, style: .time).font(.caption2).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .adaptiveMaterialBackground(.regular, in: badgeShape)
                    .overlay(badgeShape.strokeBorder(Theme.separator))
                    .position(x: min(max(inspection.point.x, 58), proxy.size.width - 84), y: 31)
                }
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                .strokeBorder(accessibilityFocused ? Theme.focusRing : .clear, lineWidth: 2)
        }
        .contentShape(Rectangle())
        .focusable()
        .focused($accessibilityFocused)
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .right, .down: stepAccessibilitySelection(by: 1)
            case .left, .up: stepAccessibilitySelection(by: -1)
            @unknown default: break
            }
        }
        .onContinuousHover { phase in
            inspectionLocation = if case .active(let point) = phase { point } else { nil }
        }
        .onChange(of: accessibilityFocused) { _, isFocused in
            if isFocused, accessibilityIndex == nil {
                accessibilityIndex = accessibilitySamples.indices.last
            } else if !isFocused {
                accessibilityIndex = nil
            }
        }
        .onChange(of: visibleSamples.count) { _, count in
            guard let index = accessibilityIndex else { return }
            accessibilityIndex = count == 0 ? nil : min(index, count - 1)
        }
        .onAppear {
            GeraldineMotion.perform(.emphasis, reduceMotion: reduceMotion || !surfaceActive) { endpointReveal = 1 }
        }
        .onDisappear { endpointReveal = 0; inspectionLocation = nil; accessibilityIndex = nil }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Battery charge history")
        .accessibilityValue(accessibilityValue(visibleSamples))
        .accessibilityHint("Use left and right arrow keys, or increment and decrement, to inspect samples.")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: stepAccessibilitySelection(by: 1)
            case .decrement: stepAccessibilitySelection(by: -1)
            @unknown default: break
            }
        }
    }

    private func displayedInspection(size: CGSize, samples: [ChargeSample], start: Date) -> (sample: ChargeSample, point: CGPoint)? {
        if let location = inspectionLocation, !samples.isEmpty {
            let fraction = Double(min(max(location.x / max(1, size.width - 36), 0), 1))
            let target = start.addingTimeInterval(range.seconds * fraction)
            if let sample = samples.min(by: { abs($0.date.timeIntervalSince(target)) < abs($1.date.timeIntervalSince(target)) }) {
                return inspection(for: sample, start: start, size: size)
            }
        }
        guard let accessibilityIndex, samples.indices.contains(accessibilityIndex) else { return nil }
        return inspection(for: samples[accessibilityIndex], start: start, size: size)
    }

    private func inspection(for sample: ChargeSample, start: Date, size: CGSize) -> (sample: ChargeSample, point: CGPoint) {
        let x = CGFloat(min(max(sample.date.timeIntervalSince(start) / max(range.seconds, 1), 0), 1)) * max(1, size.width - 36)
        let y = (1 - CGFloat(min(max(sample.level, 0), 1))) * max(1, size.height - 18)
        return (sample, CGPoint(x: x, y: y))
    }

    private func accessibilityValue(_ samples: [ChargeSample]) -> String {
        if let accessibilityIndex, samples.indices.contains(accessibilityIndex) {
            let s = samples[accessibilityIndex]
            return "\(Fmt.percent(s.level)), \(s.onAC ? "plugged in" : "on battery"), \(Self.accessibilityDateFormatter.string(from: s.date)), sample \(accessibilityIndex + 1) of \(samples.count)"
        }
        guard let latest = samples.last else {
            return currentLevel.map { "Current level \(Fmt.percent($0)); collecting history" } ?? "Collecting history"
        }
        return "Latest level \(Fmt.percent(currentLevel ?? latest.level)), \(currentOnAC ? "plugged in" : "on battery")"
    }

    private var accessibilitySamples: [ChargeSample] {
        let end = effectiveEnd
        return plotSegments(start: end.addingTimeInterval(-range.seconds), end: end).flatMap { $0 }
    }

    private func stepAccessibilitySelection(by offset: Int) {
        let samples = accessibilitySamples
        guard !samples.isEmpty else { return }
        accessibilityIndex = min(max((accessibilityIndex ?? (samples.count - 1)) + offset, 0), samples.count - 1)
    }

    private func plotSegments(start: Date, end: Date) -> [[ChargeSample]] {
        var visible: [ChargeSample] = []
        for sample in samples {
            if sample.date < start { continue }
            if sample.date > end { break }
            visible.append(sample)
        }
        if let currentLevel {
            let current = ChargeSample(date: end, level: currentLevel, onAC: currentOnAC)
            if visible.last?.date == end { visible[visible.count - 1] = current } else { visible.append(current) }
        }
        return BatteryHistoryPolicy.segments(normalizedSamples: visible, start: start, end: end)
    }

    private func axisTicks(start: Date, end: Date) -> [(date: Date, label: String)] {
        let cal = Self.gregorianCalendar
        var ticks: [(date: Date, label: String)] = []
        let component: Calendar.Component = range == .day ? .hour : .day
        let leadStep = range == .day ? 3 : 1
        let tickStep = range == .day ? 3 : 2
        var t = cal.startOfDay(for: start)
        while t < start { t = cal.date(byAdding: component, value: leadStep, to: t) ?? end.addingTimeInterval(1) }
        while t <= end {
            let label = range == .day ? hourLabel(t, cal) : Self.dayTickFormatter.string(from: t)
            ticks.append((t, label))
            guard let next = cal.date(byAdding: component, value: tickStep, to: t) else { break }
            t = next
        }
        return ticks
    }

    private func hourLabel(_ date: Date, _ cal: Calendar) -> String {
        let h = cal.component(.hour, from: date)
        if h == 0 { return "12A" }
        if h == 12 { return "12P" }
        return h < 12 ? "\(h)" : "\(h - 12)"
    }

    private static let areaFillGradient = MetricPresentationPolicy.batteryChargeGradient.opacity(0.24).swiftUI

    private static let gregorianCalendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = .autoupdatingCurrent
        return cal
    }()

    private static let dayTickFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = .autoupdatingCurrent
        df.timeZone = .autoupdatingCurrent
        df.setLocalizedDateFormatFromTemplate("MMM d")
        return df
    }()

    private static let accessibilityDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.timeZone = .autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter
    }()
}
