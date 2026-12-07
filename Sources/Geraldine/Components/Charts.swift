import SwiftUI

/// Shared path and coordinate assembly for the spark graphs.
private enum SparkPath {
    /// A polyline through the points and the closed area from the same points down
    /// to the baseline, built together in one pass over the points.
    static func run(through points: [CGPoint], baselineY: CGFloat) -> (line: Path, area: Path) {
        var line = Path()
        var area = Path()
        guard let first = points.first, let last = points.last else { return (line, area) }
        line.move(to: first)
        area.move(to: CGPoint(x: first.x, y: baselineY))
        area.addLine(to: first)
        for point in points.dropFirst() {
            line.addLine(to: point)
            area.addLine(to: point)
        }
        area.addLine(to: CGPoint(x: last.x, y: baselineY))
        area.closeSubpath()
        return (line, area)
    }

    static func line(from start: CGPoint, to end: CGPoint) -> Path {
        Path {
            $0.move(to: start)
            $0.addLine(to: end)
        }
    }

    static func point(timestamp: TimeInterval, value: Double, timeline: TimelineWindow,
                      domain: ClosedRange<Double>, minSpan: Double, in size: CGSize) -> CGPoint {
        let span = max(domain.upperBound - domain.lowerBound, minSpan)
        let normalized = min(max((value - domain.lowerBound) / span, 0), 1)
        return CGPoint(x: size.width * CGFloat(timeline.fraction(for: timestamp)),
                       y: size.height * (1 - CGFloat(normalized)))
    }
}

private enum ChartAccessibility {
    static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .medium
        return formatter
    }()

    static func sample<S>(_ samples: [S], at index: Int?) -> S? {
        guard let index, samples.indices.contains(index) else { return nil }
        return samples[index]
    }
}

/// Prepares timeline data without allowing point reduction to erase a real
/// collection gap. Each continuous raw run is reduced independently, preserving
/// the samples on both sides of every gap.
enum TimelineChartRendering {
    static func segments<S: TimelineSample>(
        samples: [S], timeline: TimelineWindow, gapThreshold: TimeInterval, maximumPointCount: Int?
    ) -> [[S]] {
        timeline.segments(samples, gapThreshold: gapThreshold).map {
            timeline.downsample($0, maximumCount: maximumPointCount)
        }
    }

    fileprivate static func prepare<S: TimelineSample>(
        samples: [S], now: Date, window: TimeInterval, gapThreshold: TimeInterval, maximumPointCount: Int?
    ) -> (timeline: TimelineWindow, visible: [S], segments: [[S]]) {
        let timeline = TimelineWindow(end: now.timeIntervalSinceReferenceDate, duration: window)
        let visible = timeline.visible(samples)
        let segments = segments(samples: visible, timeline: timeline,
                                gapThreshold: gapThreshold, maximumPointCount: maximumPointCount)
        return (timeline, visible, segments)
    }
}

/// Shared empty-state / plot-field / overlay canvas for `TimelineSparkGraph` and `NetworkTimelineGraph`.
private struct TimelinePlotFrame<Series: View, Overlay: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    let isEmpty: Bool
    let fieldTint: Color
    @ViewBuilder let series: (CGSize) -> Series
    @ViewBuilder let overlay: () -> Overlay

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if isEmpty {
                    VStack(spacing: 4) {
                        Image(systemName: "chart.line.uptrend.xyaxis").font(.system(size: 13, weight: .semibold))
                        Text("Collecting History…").font(.caption2.weight(.medium))
                    }
                    .foregroundStyle(fieldTint.opacity(0.75))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.primary.opacity(0.025),
                                in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Collecting History")
                    .transition(.opacity)
                } else {
                    ZStack {
                        ChartPlotField(tint: fieldTint)
                        series(geo.size)
                    }
                    .transition(.opacity)
                }
                overlay()
            }
            .animation(GeraldineMotion.animation(.standard, reduceMotion: reduceMotion || !surfaceActive),
                       value: isEmpty)
        }
    }
}

/// Filled single-series sparkline on a fixed time domain. Values retain their actual
/// timestamps, so partial history enters at the right edge and scrolls left over time.
struct TimelineSparkGraph: View {
    @State private var accessibilityIndex: Int?
    var samples: [MetricSample]
    var window: TimeInterval
    var now: Date
    var tint: Color
    var gradient: MetricGradientSpec? = nil
    var domain: ClosedRange<Double>?
    var sampleColor: ((Double) -> Color)? = nil
    var showsLatestEndpoint = true
    var gapThreshold: TimeInterval = SystemMonitor.chartSampleGapThreshold
    var maximumPointCount: Int? = nil
    var inspectionValueFormatter: ((Double) -> String)? = nil
    var inspectionAccessibilityLabel: String = "Metric history"
    var inspectionTime: Binding<TimeInterval?>? = nil

    @ViewBuilder var body: some View {
        let (timeline, visible, segments) = TimelineChartRendering.prepare(
            samples: samples, now: now, window: window,
            gapThreshold: gapThreshold, maximumPointCount: maximumPointCount
        )
        let resolvedDomain = domain ?? Self.fittedDomain(visible)
        let rendered = inspectionValueFormatter != nil ? segments.flatMap { $0 } : []
        let frame = TimelinePlotFrame(isEmpty: segments.isEmpty, fieldTint: tint) { size in
            TimelineSeries(
                runs: segments.map { segment in
                    ChartRun(points: segment.map {
                        SparkPath.point(timestamp: $0.timestamp, value: $0.value, timeline: timeline,
                                        domain: resolvedDomain, minSpan: 1, in: size)
                    }, tint: segment.last.flatMap { sampleColor?($0.value) } ?? tint)
                },
                baselineY: size.height, area: areaShading, line: lineShading,
                showsLatestEndpoint: showsLatestEndpoint
            )
        } overlay: {
            if let inspectionValueFormatter {
                TimelineInspectionOverlay(
                    samples: visible, timeline: timeline, domain: resolvedDomain,
                    tint: tint, sampleColor: sampleColor, valueFormatter: inspectionValueFormatter,
                    accessibilitySample: ChartAccessibility.sample(rendered, at: accessibilityIndex),
                    gapThreshold: gapThreshold, sharedTime: inspectionTime
                )
            }
        }

        if let inspectionValueFormatter {
            frame
                .onChange(of: accessibilityIndex) { _, index in
                    inspectionTime?.wrappedValue = ChartAccessibility.sample(rendered, at: index)?.timestamp
                }
                .modifier(ChartSampleSelection(index: $accessibilityIndex, samples: rendered,
                                               label: inspectionAccessibilityLabel) {
                    inspectionValueFormatter($0.value)
                })
        } else {
            frame
        }
    }

    private static func fittedDomain(_ samples: [MetricSample]) -> ClosedRange<Double> {
        guard let first = samples.first else { return 0...1 }
        var low = first.value
        var high = first.value
        for sample in samples.dropFirst() {
            if sample.value < low { low = sample.value }
            if sample.value > high { high = sample.value }
        }
        let padding = max(max(high - low, 1) * 0.18, 1)
        return (low - padding)...(high + padding)
    }

    private var lineShading: AnyShapeStyle {
        gradient.map { AnyShapeStyle(LinearGradient(gradient: $0.swiftUI, startPoint: .top, endPoint: .bottom)) }
            ?? AnyShapeStyle(tint.gradient)
    }

    private var areaShading: AnyShapeStyle {
        if let gradient {
            return AnyShapeStyle(LinearGradient(gradient: gradient.opacity(0.22).swiftUI,
                                                startPoint: .top, endPoint: .bottom))
        }
        return AnyShapeStyle(LinearGradient(colors: [tint.opacity(0.32), tint.opacity(0.03)],
                                            startPoint: .top, endPoint: .bottom))
    }
}

/// Two overlaid network throughput series on a fixed time domain. Uses sample timestamps
/// so a 5-minute window starts scrolling immediately and preserves sampling gaps.
struct NetworkTimelineGraph: View {
    @State private var accessibilityIndex: Int?
    var samples: [NetworkSample]
    var window: TimeInterval
    var now: Date
    var downTint: Color
    var upTint: Color
    var downReference: Double? = nil
    var upReference: Double? = nil
    var gapThreshold: TimeInterval = SystemMonitor.chartSampleGapThreshold
    var showsInspection = false
    var rateUnit: NetworkRateUnit = .bytesPerSecond
    /// Cap rendered points per segment. Always-visible charts should downsample:
    /// path assembly over the full 5-minute history was the hottest app symbol in profiles.
    var maximumPointCount: Int? = nil

    @ViewBuilder var body: some View {
        let (timeline, visible, segments) = TimelineChartRendering.prepare(
            samples: samples, now: now, window: window,
            gapThreshold: gapThreshold, maximumPointCount: maximumPointCount
        )
        let scale = max(visible.reduce(0) { max($0, $1.down, $1.up) }, downReference ?? 0, upReference ?? 0, 1)
        let frame = TimelinePlotFrame(isEmpty: segments.isEmpty, fieldTint: downTint) { size in
            referenceLine(downReference, scale: scale, tint: downTint, in: size)
            referenceLine(upReference, scale: scale, tint: upTint, in: size)
            series(segments, timeline: timeline, scale: scale, value: \.down, tint: downTint, in: size)
            series(segments, timeline: timeline, scale: scale, value: \.up, tint: upTint, in: size)
        } overlay: {
            if showsInspection {
                NetworkInspectionOverlay(
                    samples: visible, timeline: timeline, downTint: downTint, upTint: upTint,
                    accessibilitySample: ChartAccessibility.sample(visible, at: accessibilityIndex),
                    rateUnit: rateUnit
                )
            }
        }

        if showsInspection {
            frame.modifier(ChartSampleSelection(index: $accessibilityIndex, samples: visible,
                                                label: "Network throughput history") {
                "Download \(Fmt.compactRate($0.down, unit: rateUnit)), upload \(Fmt.compactRate($0.up, unit: rateUnit))"
            })
        } else {
            frame
        }
    }

    private func series(_ segments: [[NetworkSample]], timeline: TimelineWindow, scale: Double,
                        value: KeyPath<NetworkSample, Double>, tint: Color, in size: CGSize) -> some View {
        TimelineSeries(
            runs: segments.map { segment in
                ChartRun(points: segment.map {
                    SparkPath.point(timestamp: $0.timestamp, value: $0[keyPath: value],
                                    timeline: timeline, domain: 0...scale, minSpan: 1, in: size)
                }, tint: tint)
            },
            baselineY: size.height,
            area: LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.02)], startPoint: .top, endPoint: .bottom),
            line: tint,
            showsLatestEndpoint: true
        )
    }

    @ViewBuilder
    private func referenceLine(_ value: Double?, scale: Double, tint: Color, in size: CGSize) -> some View {
        if let value, value.isFinite, value > 0 {
            let y = size.height * (1 - CGFloat(min(max(value / scale, 0), 1)))
            SparkPath.line(from: CGPoint(x: 0, y: y), to: CGPoint(x: size.width, y: y))
                .stroke(tint.opacity(0.34), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3, 4]))
        }
    }
}

/// Keyboard and VoiceOver stepping through a chart's samples: arrow keys or
/// increment/decrement move the selection, which the inspection overlay shows.
private struct ChartSampleSelection<Sample: TimelineSample>: ViewModifier {
    @FocusState private var focused: Bool
    @Binding var index: Int?
    let samples: [Sample]
    let label: String
    let describe: (Sample) -> String

    func body(content: Content) -> some View {
        content
            .overlay {
                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                    .strokeBorder(focused ? Theme.focusRing : .clear, lineWidth: 2)
            }
            .contentShape(Rectangle())
            .focusable().focused($focused).focusEffectDisabled()
            .onMoveCommand { direction in
                switch direction {
                case .right, .down: step(by: 1)
                case .left, .up: step(by: -1)
                @unknown default: break
                }
            }
            .onChange(of: focused) { _, isFocused in index = isFocused ? (index ?? samples.indices.last) : nil }
            .onChange(of: samples.count) { _, count in
                if let index { self.index = count == 0 ? nil : min(index, count - 1) }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityValue(value)
            .accessibilityHint("Use left and right arrow keys, or increment and decrement, to inspect samples.")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: step(by: 1)
                case .decrement: step(by: -1)
                @unknown default: break
                }
            }
    }

    private var value: String {
        guard !samples.isEmpty else { return "Collecting history" }
        let selected = min(max(index ?? (samples.count - 1), 0), samples.count - 1)
        let sample = samples[selected]
        let time = ChartAccessibility.timeFormatter.string(from: Date(timeIntervalSinceReferenceDate: sample.timestamp))
        return "\(describe(sample)) at \(time), sample \(selected + 1) of \(samples.count)"
    }

    private func step(by offset: Int) {
        guard !samples.isEmpty else { return }
        index = min(max((index ?? (samples.count - 1)) + offset, 0), samples.count - 1)
    }
}

private struct ChartRun {
    let points: [CGPoint]
    let tint: Color
}

/// A series as its runs: filled area + stroked polyline per run, isolated sample dot, and endpoint mark.
private struct TimelineSeries<Area: ShapeStyle, Line: ShapeStyle>: View {
    let runs: [ChartRun]
    let baselineY: CGFloat
    let area: Area
    let line: Line
    let showsLatestEndpoint: Bool

    var body: some View {
        ForEach(runs.indices, id: \.self) { index in
            let run = runs[index]
            let marksEndpoint = showsLatestEndpoint && index == runs.indices.last
            if run.points.count == 1, let point = run.points.first {
                // No .id(timestamp): endpoints move to the new sample instead of re-animating every tick.
                if marksEndpoint {
                    ChartEndpoint(point: point, tint: run.tint)
                } else {
                    Circle().fill(run.tint).frame(width: 4, height: 4).position(point).accessibilityHidden(true)
                }
            } else {
                let paths = SparkPath.run(through: run.points, baselineY: baselineY)
                paths.area.fill(area)
                // One stroked polyline avoids recreating an animating newest-segment view on every sample.
                paths.line.stroke(line, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                if marksEndpoint, let last = run.points.last {
                    ChartEndpoint(point: last, tint: run.tint)
                }
            }
        }
    }
}

private struct ChartPlotField: View {
    private static let gridFractions: [CGFloat] = [0.33, 0.66]
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous).fill(tint.opacity(0.025))
                ForEach(Self.gridFractions, id: \.self) { fraction in
                    let y = proxy.size.height * fraction
                    SparkPath.line(from: CGPoint(x: 0, y: y), to: CGPoint(x: proxy.size.width, y: y))
                        .stroke(Theme.separator.opacity(0.7), style: StrokeStyle(lineWidth: 0.7, dash: [2, 4]))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ChartEndpoint: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    @State private var revealed = false
    let point: CGPoint
    let tint: Color

    var body: some View {
        let visible = reduceMotion || !surfaceActive || revealed
        Circle().fill(tint).frame(width: 6, height: 6)
            .overlay(Circle().stroke(tint.opacity(0.28), lineWidth: 5))
            .shadow(color: tint.opacity(0.30), radius: 4)
            .scaleEffect(visible ? 1 : 0.72)
            .opacity(visible ? 1 : 0)
            .position(point)
            .onAppear {
                guard surfaceActive, let anim = GeraldineMotion.animation(.standard, reduceMotion: reduceMotion) else {
                    revealed = true
                    return
                }
                withAnimation(anim) { revealed = true }
            }
            .accessibilityHidden(true)
    }
}

private extension View {
    /// Floating readout chrome shared by both inspection overlays.
    func inspectionBubble() -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
        return padding(.horizontal, 8).padding(.vertical, 5)
            .adaptiveMaterialBackground(.regular, in: shape)
            .overlay(shape.strokeBorder(Theme.separator))
    }
}

private func inspectionGuide(x: CGFloat, height: CGFloat, tint: Color) -> some View {
    SparkPath.line(from: CGPoint(x: x, y: 0), to: CGPoint(x: x, y: height))
        .stroke(tint, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
}

private struct TimelineInspectionOverlay: View {
    let samples: [MetricSample]
    let timeline: TimelineWindow
    let domain: ClosedRange<Double>
    let tint: Color
    let sampleColor: ((Double) -> Color)?
    let valueFormatter: (Double) -> String
    let accessibilitySample: MetricSample?
    let gapThreshold: TimeInterval
    let sharedTime: Binding<TimeInterval?>?
    @State private var pointerTime: TimeInterval?

    private var inspectedTime: TimeInterval? {
        if let sharedTime { return sharedTime.wrappedValue }
        return pointerTime ?? accessibilitySample?.timestamp
    }

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let time = inspectedTime, timeline.contains(time) {
                    let sample = ChartInspection.sample(at: time, samples: samples,
                                                        timeline: timeline, gapThreshold: gapThreshold)
                    let x = proxy.size.width * timeline.fraction(for: time)
                    let pointTint = sample.map { sampleColor?($0.value) ?? tint } ?? tint
                    inspectionGuide(x: x, height: proxy.size.height, tint: pointTint.opacity(0.42))
                    if let sample {
                        Circle().fill(pointTint).frame(width: 8, height: 8)
                            .position(SparkPath.point(timestamp: sample.timestamp, value: sample.value,
                                                      timeline: timeline, domain: domain,
                                                      minSpan: 0.0001, in: proxy.size))
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(sample.map { valueFormatter($0.value) } ?? "No sample")
                            .font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(pointTint)
                        Text(Date(timeIntervalSinceReferenceDate: sample?.timestamp ?? time),
                             format: .dateTime.hour().minute().second())
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .inspectionBubble()
                    .position(x: min(max(x, 54), max(54, proxy.size.width - 54)), y: 24)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): select(x: point.x, width: proxy.size.width)
                case .ended: clearPointer()
                }
            }
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { select(x: $0.location.x, width: proxy.size.width) }
                .onEnded { _ in clearPointer() })
            .onDisappear { clearPointer() }
        }
    }

    private func select(x: CGFloat, width: CGFloat) {
        guard width > 0 else { return }
        let time = ChartInspection.timestamp(fraction: Double(x / width), in: timeline)
        pointerTime = time
        sharedTime?.wrappedValue = time
    }

    private func clearPointer() {
        if let pointerTime, sharedTime?.wrappedValue == pointerTime { sharedTime?.wrappedValue = nil }
        pointerTime = nil
    }
}

private struct NetworkInspectionOverlay: View {
    let samples: [NetworkSample]
    let timeline: TimelineWindow
    let downTint, upTint: Color
    let accessibilitySample: NetworkSample?
    let rateUnit: NetworkRateUnit
    @State private var location: CGPoint?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let sample = inspectedSample(width: proxy.size.width) {
                    let x = proxy.size.width * CGFloat(timeline.fraction(for: sample.timestamp))
                    inspectionGuide(x: x, height: proxy.size.height, tint: Theme.focusRing.opacity(0.45))
                    VStack(alignment: .leading, spacing: 2) {
                        Label(Fmt.compactRate(sample.down, unit: rateUnit), systemImage: "arrow.down")
                            .foregroundStyle(downTint)
                        Label(Fmt.compactRate(sample.up, unit: rateUnit), systemImage: "arrow.up")
                            .foregroundStyle(upTint)
                        Text(Date(timeIntervalSinceReferenceDate: sample.timestamp), style: .time)
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .inspectionBubble()
                    .position(x: min(max(x, 58), proxy.size.width - 58), y: 30)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): location = point
                case .ended: location = nil
                }
            }
        }
    }

    /// Hover snaps to the nearest sample even across gaps; arrow keys fall back to accessibility selection.
    private func inspectedSample(width: CGFloat) -> NetworkSample? {
        guard let location else { return accessibilitySample }
        guard width > 0,
              let target = ChartInspection.timestamp(fraction: Double(location.x / width), in: timeline) else {
            return nil
        }
        return ChartInspection.nearest(to: target, in: samples)
    }
}

struct DonutSegment: Identifiable {
    var label: String
    var value: Double
    var color: Color
    var id: String { label }
}

/// Segmented donut with a center label. Segments render in order.
struct DonutChart: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
    @State private var revealProgress: CGFloat = 0

    var segments: [DonutSegment]
    var centerTitle: String
    var centerSubtitle: String
    var lineWidth: CGFloat = 26
    var centerTitleColor: Color = .primary

    private var ranges: [(seg: DonutSegment, start: CGFloat, end: CGFloat)] {
        let total = max(segments.reduce(0) { $0 + $1.value }, 0.0001)
        var acc: CGFloat = 0
        return segments.map { seg in
            let start = acc
            acc += CGFloat(seg.value / total)
            return (seg, start, acc)
        }
    }

    var body: some View {
        ZStack {
            Circle().stroke(Color.primary.opacity(0.06), lineWidth: lineWidth)
            ForEach(ranges, id: \.seg.id) { r in
                Circle()
                    .trim(from: r.start * revealProgress,
                          to: max((r.start * revealProgress) + 0.001, r.end * revealProgress))
                    .stroke(r.seg.color.gradient, style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
            }
            VStack(spacing: 2) {
                Text(centerTitle).font(.rounded(24, .bold)).foregroundStyle(centerTitleColor)
                Text(centerSubtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            guard surfaceActive, !reduceMotion,
                  let anim = GeraldineMotion.animation(.emphasis, reduceMotion: false) else {
                revealProgress = 1
                return
            }
            withAnimation(anim) { revealProgress = 1 }
        }
        .onDisappear { revealProgress = 0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(centerSubtitle)
        .accessibilityValue(centerTitle)
    }
}
