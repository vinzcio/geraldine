import SwiftUI

/// Shared path assembly for the spark graphs.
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

    static func horizontal(y: CGFloat, width: CGFloat) -> Path {
        Path { path in
            path.move(to: CGPoint(x: 0, y: y))
            path.addLine(to: CGPoint(x: width, y: y))
        }
    }

    static func vertical(x: CGFloat, height: CGFloat) -> Path {
        Path { path in
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: height))
        }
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
        samples: [S],
        timeline: TimelineWindow,
        gapThreshold: TimeInterval,
        maximumPointCount: Int?
    ) -> [[S]] {
        timeline.segments(samples, gapThreshold: gapThreshold).map { segment in
            timeline.downsample(segment, maximumCount: maximumPointCount)
        }
    }
}

/// Filled single-series sparkline on a fixed time domain. Values retain their actual
/// timestamps, so partial history enters at the right edge and scrolls left over time.
struct TimelineSparkGraph: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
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

    /// Everything one render needs, derived once per body instead of once per point.
    private struct Plot {
        let timeline: TimelineWindow
        let visible: [MetricSample]
        let segments: [[MetricSample]]
        let rendered: [MetricSample]
        let domain: ClosedRange<Double>

        func point(_ sample: MetricSample, in size: CGSize) -> CGPoint {
            let span = max(domain.upperBound - domain.lowerBound, 1)
            let normalized = min(max((sample.value - domain.lowerBound) / span, 0), 1)
            return CGPoint(x: size.width * CGFloat(timeline.fraction(for: sample.timestamp)),
                           y: size.height * (1 - CGFloat(normalized)))
        }
    }

    @ViewBuilder
    var body: some View {
        let plot = makePlot()
        if let inspectionValueFormatter {
            chart(plot)
                .onChange(of: accessibilityIndex) { _, index in
                    inspectionTime?.wrappedValue = ChartAccessibility.sample(plot.rendered, at: index)?.timestamp
                }
                .modifier(ChartSampleSelection(index: $accessibilityIndex,
                                               samples: plot.rendered,
                                               label: inspectionAccessibilityLabel) {
                    inspectionValueFormatter($0.value)
                })
        } else {
            chart(plot)
        }
    }

    private func makePlot() -> Plot {
        let timeline = TimelineWindow(end: now.timeIntervalSinceReferenceDate, duration: window)
        let visible = timeline.visible(samples)
        let segments = TimelineChartRendering.segments(
            samples: visible,
            timeline: timeline,
            gapThreshold: gapThreshold,
            maximumPointCount: maximumPointCount
        )
        return Plot(timeline: timeline, visible: visible, segments: segments,
                    rendered: segments.flatMap { $0 },
                    domain: domain ?? Self.fittedDomain(visible))
    }

    private static func fittedDomain(_ samples: [MetricSample]) -> ClosedRange<Double> {
        guard let low = samples.lazy.map(\.value).min(), let high = samples.lazy.map(\.value).max() else {
            return 0...1
        }
        let span = max(high - low, 1)
        let padding = max(span * 0.18, 1)
        return (low - padding)...(high + padding)
    }

    private func chart(_ plot: Plot) -> some View {
        GeometryReader { geo in
            ZStack {
                content(plot, in: geo.size)
                if let inspectionValueFormatter {
                    TimelineInspectionOverlay(
                        samples: plot.visible,
                        timeline: plot.timeline,
                        domain: plot.domain,
                        tint: tint,
                        sampleColor: sampleColor,
                        valueFormatter: inspectionValueFormatter,
                        accessibilitySample: ChartAccessibility.sample(plot.rendered, at: accessibilityIndex),
                        gapThreshold: gapThreshold,
                        sharedTime: inspectionTime
                    )
                }
            }
            .animation(GeraldineMotion.animation(.standard,
                                                 reduceMotion: reduceMotion || !surfaceActive),
                       value: plot.segments.isEmpty)
        }
    }

    private var lineShading: AnyShapeStyle {
        if let gradient {
            return AnyShapeStyle(LinearGradient(gradient: gradient.swiftUI,
                                                startPoint: .top, endPoint: .bottom))
        }
        return AnyShapeStyle(tint.gradient)
    }

    private var areaShading: AnyShapeStyle {
        if let gradient {
            return AnyShapeStyle(LinearGradient(gradient: gradient.opacity(0.22).swiftUI,
                                                startPoint: .top, endPoint: .bottom))
        }
        return AnyShapeStyle(LinearGradient(colors: [tint.opacity(0.32), tint.opacity(0.03)],
                                            startPoint: .top, endPoint: .bottom))
    }

    @ViewBuilder
    private func content(_ plot: Plot, in size: CGSize) -> some View {
        if !plot.segments.isEmpty {
            ZStack {
                ChartPlotField(tint: tint)
                TimelineSeries(
                    runs: plot.segments.map { segment in
                        ChartRun(points: segment.map { plot.point($0, in: size) },
                                 tint: segment.last.flatMap { sampleColor?($0.value) } ?? tint)
                    },
                    baselineY: size.height,
                    area: areaShading,
                    line: lineShading,
                    showsLatestEndpoint: showsLatestEndpoint
                )
            }
            .transition(.opacity)
        } else {
            CollectingHistoryState(tint: tint)
                .transition(.opacity)
        }
    }
}

/// Two overlaid network throughput series on a fixed time domain. Unlike the
/// count-based spark graphs, this chart uses sample timestamps for x-positioning
/// so a 5-minute window starts scrolling immediately and preserves sampling gaps.
struct NetworkTimelineGraph: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.geraldineSurfaceActive) private var surfaceActive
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
    /// path assembly over the full 5-minute history was the hottest app symbol
    /// in profiles, and the extra points are invisible at chart heights.
    var maximumPointCount: Int? = nil

    /// Everything one render needs, derived once per body.
    private struct Plot {
        let timeline: TimelineWindow
        let visible: [NetworkSample]
        let segments: [[NetworkSample]]
        let scale: Double

        func point(_ sample: NetworkSample, value: Double, in size: CGSize) -> CGPoint {
            let x = timeline.fraction(for: sample.timestamp)
            let y = min(max(value / scale, 0), 1)
            return CGPoint(x: size.width * CGFloat(x),
                           y: size.height * (1 - CGFloat(y)))
        }
    }

    @ViewBuilder
    var body: some View {
        let plot = makePlot()
        if showsInspection {
            chart(plot)
                .modifier(ChartSampleSelection(index: $accessibilityIndex,
                                               samples: plot.visible,
                                               label: "Network throughput history") { sample in
                    "Download \(Fmt.compactRate(sample.down, unit: rateUnit)), upload \(Fmt.compactRate(sample.up, unit: rateUnit))"
                })
        } else {
            chart(plot)
        }
    }

    private func makePlot() -> Plot {
        let timeline = TimelineWindow(end: now.timeIntervalSinceReferenceDate, duration: window)
        let visible = timeline.visible(samples)
        let segments = TimelineChartRendering.segments(
            samples: visible,
            timeline: timeline,
            gapThreshold: gapThreshold,
            maximumPointCount: maximumPointCount
        )
        let samplePeak = visible.reduce(0) { peak, sample in
            max(peak, sample.down, sample.up)
        }
        return Plot(timeline: timeline, visible: visible, segments: segments,
                    scale: max(samplePeak, downReference ?? 0, upReference ?? 0, 1))
    }

    private func chart(_ plot: Plot) -> some View {
        GeometryReader { geo in
            ZStack {
                content(plot, in: geo.size)
                if showsInspection {
                    NetworkInspectionOverlay(
                        samples: plot.visible,
                        timeline: plot.timeline,
                        downTint: downTint,
                        upTint: upTint,
                        accessibilitySample: ChartAccessibility.sample(plot.visible, at: accessibilityIndex),
                        rateUnit: rateUnit
                    )
                }
            }
            .animation(GeraldineMotion.animation(.standard,
                                                 reduceMotion: reduceMotion || !surfaceActive),
                       value: plot.segments.isEmpty)
        }
    }

    @ViewBuilder
    private func content(_ plot: Plot, in size: CGSize) -> some View {
        if plot.segments.isEmpty {
            CollectingHistoryState(tint: downTint)
                .transition(.opacity)
        } else {
            ZStack {
                ChartPlotField(tint: downTint)
                referenceLine(downReference, scale: plot.scale, tint: downTint, in: size)
                referenceLine(upReference, scale: plot.scale, tint: upTint, in: size)
                series(plot, value: \.down, tint: downTint, in: size)
                series(plot, value: \.up, tint: upTint, in: size)
            }
            .transition(.opacity)
        }
    }

    private func series(_ plot: Plot, value: KeyPath<NetworkSample, Double>,
                        tint: Color, in size: CGSize) -> some View {
        TimelineSeries(
            runs: plot.segments.map { segment in
                ChartRun(points: segment.map { plot.point($0, value: $0[keyPath: value], in: size) },
                         tint: tint)
            },
            baselineY: size.height,
            area: LinearGradient(colors: [tint.opacity(0.22), tint.opacity(0.02)],
                                 startPoint: .top, endPoint: .bottom),
            line: tint,
            showsLatestEndpoint: true
        )
    }

    @ViewBuilder
    private func referenceLine(_ value: Double?, scale: Double, tint: Color, in size: CGSize) -> some View {
        if let value, value.isFinite, value > 0 {
            SparkPath.horizontal(y: size.height * (1 - CGFloat(min(max(value / scale, 0), 1))),
                                 width: size.width)
                .stroke(tint.opacity(0.34),
                        style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [3, 4]))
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
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onMoveCommand { direction in
                switch direction {
                case .right, .down: step(by: 1)
                case .left, .up: step(by: -1)
                @unknown default: break
                }
            }
            .onChange(of: focused) { _, isFocused in
                if isFocused, index == nil {
                    index = samples.indices.last
                } else if !isFocused {
                    index = nil
                }
            }
            .onChange(of: samples.count) { _, count in
                guard let index else { return }
                self.index = count == 0 ? nil : min(index, count - 1)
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
        let current = index ?? (samples.count - 1)
        index = min(max(current + offset, 0), samples.count - 1)
    }
}

/// One continuous run of plotted points and the tint of its newest sample.
private struct ChartRun {
    let points: [CGPoint]
    let tint: Color
}

/// A series as its runs: a filled area under a stroked polyline per run, a dot for an
/// isolated sample, and the endpoint mark on the newest run.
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
                // No .id(timestamp): endpoints move to the new sample instead of
                // being recreated (and re-animated) once per tick.
                if marksEndpoint {
                    ChartEndpoint(point: point, tint: run.tint)
                } else {
                    ChartSamplePoint(point: point, tint: run.tint)
                }
            } else {
                let paths = SparkPath.run(through: run.points, baselineY: baselineY)
                paths.area.fill(area)
                // One stroked polyline. The old draw-in of the newest segment
                // recreated an animating view every sample — a permanent ~25%
                // animation duty cycle for an effect invisible at 1-2px scale.
                paths.line
                    .stroke(line, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                if marksEndpoint, let last = run.points.last {
                    ChartEndpoint(point: last, tint: run.tint)
                }
            }
        }
    }
}

private struct ChartPlotField: View {
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
                    .fill(tint.opacity(0.025))
                ForEach([CGFloat(0.33), CGFloat(0.66)], id: \.self) { fraction in
                    SparkPath.horizontal(y: proxy.size.height * fraction, width: proxy.size.width)
                        .stroke(Theme.separator.opacity(0.7), style: StrokeStyle(lineWidth: 0.7, dash: [2, 4]))
                }
            }
        }
        .accessibilityHidden(true)
    }
}

private struct ChartSamplePoint: View {
    let point: CGPoint
    let tint: Color

    var body: some View {
        Circle()
            .fill(tint)
            .frame(width: 4, height: 4)
            .position(point)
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
        Circle()
            .fill(tint)
            .frame(width: 6, height: 6)
            .overlay(Circle().stroke(tint.opacity(0.28), lineWidth: 5))
            .shadow(color: tint.opacity(0.30), radius: 4)
            .scaleEffect(reduceMotion || !surfaceActive || revealed ? 1 : 0.72)
            .opacity(reduceMotion || !surfaceActive || revealed ? 1 : 0)
            .position(point)
            .onAppear {
                guard surfaceActive,
                      let animation = GeraldineMotion.animation(.standard, reduceMotion: reduceMotion) else {
                    revealed = true
                    return
                }
                withAnimation(animation) { revealed = true }
            }
            .accessibilityHidden(true)
    }
}

private extension View {
    /// The floating readout chrome both inspection overlays share.
    func inspectionBubble() -> some View {
        padding(.horizontal, 8)
            .padding(.vertical, 5)
            .adaptiveMaterialBackground(
                .regular,
                in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous)
            )
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous).strokeBorder(Theme.separator))
    }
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
                    SparkPath.vertical(x: x, height: proxy.size.height)
                        .stroke(pointTint.opacity(0.42), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

                    if let sample {
                        Circle()
                            .fill(pointTint)
                            .frame(width: 8, height: 8)
                            .position(point(for: sample, in: proxy.size))
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(sample.map { valueFormatter($0.value) } ?? "No sample")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(pointTint)
                        Text(Date(timeIntervalSinceReferenceDate: sample?.timestamp ?? time),
                             format: .dateTime.hour().minute().second())
                            .font(.caption2)
                            .foregroundStyle(.secondary)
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
        if let pointerTime, sharedTime?.wrappedValue == pointerTime {
            sharedTime?.wrappedValue = nil
        }
        pointerTime = nil
    }

    private func point(for sample: MetricSample, in size: CGSize) -> CGPoint {
        let span = max(domain.upperBound - domain.lowerBound, 0.0001)
        let y = min(max((sample.value - domain.lowerBound) / span, 0), 1)
        return CGPoint(x: size.width * CGFloat(timeline.fraction(for: sample.timestamp)),
                       y: size.height * (1 - CGFloat(y)))
    }
}

private struct NetworkInspectionOverlay: View {
    let samples: [NetworkSample]
    let timeline: TimelineWindow
    let downTint: Color
    let upTint: Color
    let accessibilitySample: NetworkSample?
    let rateUnit: NetworkRateUnit

    @State private var location: CGPoint?

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                if let sample = inspectedSample(width: proxy.size.width) {
                    let x = proxy.size.width * CGFloat(timeline.fraction(for: sample.timestamp))
                    SparkPath.vertical(x: x, height: proxy.size.height)
                        .stroke(Theme.focusRing.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))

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

    /// Hover snaps to the nearest sample even across gaps; arrow keys fall back
    /// to the accessibility selection.
    private func inspectedSample(width: CGFloat) -> NetworkSample? {
        guard let location else { return accessibilitySample }
        guard width > 0 else { return nil }
        let target = timeline.start + (Double(min(max(location.x / width, 0), 1)) * timeline.duration)
        return ChartInspection.nearest(to: target, in: samples)
    }
}

private struct CollectingHistoryState: View {
    var tint: Color

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(.system(size: 13, weight: .semibold))
            Text("Collecting History…")
                .font(.caption2.weight(.medium))
        }
        .foregroundStyle(tint.opacity(0.75))
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.primary.opacity(0.025), in: RoundedRectangle(cornerRadius: Theme.Radius.badge, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Collecting History")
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
                    .trim(
                        from: r.start * revealProgress,
                        to: max((r.start * revealProgress) + 0.001, r.end * revealProgress)
                    )
                    .stroke(r.seg.color.gradient,
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                    .rotationEffect(.degrees(-90))
            }
            VStack(spacing: 2) {
                Text(centerTitle).font(.rounded(24, .bold)).foregroundStyle(centerTitleColor)
                Text(centerSubtitle).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onAppear {
            guard surfaceActive, !reduceMotion,
                  let animation = GeraldineMotion.animation(.emphasis, reduceMotion: false) else {
                revealProgress = 1
                return
            }
            withAnimation(animation) { revealProgress = 1 }
        }
        .onDisappear { revealProgress = 0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(centerSubtitle)
        .accessibilityValue(centerTitle)
    }
}
