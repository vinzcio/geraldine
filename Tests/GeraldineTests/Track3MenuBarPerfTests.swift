import AppKit
import Foundation
import Testing
@testable import Geraldine

/// Correctness and timing guards for the status-item renderer and the chart
/// inspection lookups. Budgets are deliberately loose (an order of magnitude above
/// measured costs) so they catch regressions to per-frame redraw work without
/// flaking on a busy machine; the measured averages are printed for comparison.
@MainActor
struct Track3MenuBarPerfTests {
    // MARK: Fixtures

    private static let end: TimeInterval = 10_000

    private static func plan(label: String, color: NSColor = .systemGreen,
                             sampleCount: Int = 60) -> StatusPlan {
        let samples = (0..<sampleCount).map { index in
            StatusRenderSignature.Sample(timestamp: end - Double(sampleCount - 1 - index),
                                         value: 0.45 + 0.35 * sin(Double(index) / 6))
        }
        return StatusPlan(kind: .cpu, samples: samples, timelineDuration: 60, timelineEnd: end,
                          label: label, widthSample: "100%", color: color,
                          animationValue: nil, domain: 0...1)
    }

    /// Samples with a collection gap (`gapThreshold` 3) and a session change.
    private static func history(count: Int) -> [MetricSample] {
        let first = UUID()
        let second = UUID()
        var samples: [MetricSample] = []
        var time: TimeInterval = 0
        for index in 0..<count {
            time += index % 97 == 0 ? 7 : (index % 5 == 0 ? 1.5 : 1)
            samples.append(MetricSample(timestamp: time, value: Double(index % 100) / 100,
                                        sessionID: index < count / 2 ? first : second))
        }
        return samples
    }

    /// The previous linear lookup, kept as the reference the binary search must match.
    private static func linearSample(at timestamp: TimeInterval, samples: [MetricSample],
                                     timeline: TimelineWindow, gapThreshold: TimeInterval) -> MetricSample? {
        guard timestamp.isFinite, timeline.contains(timestamp) else { return nil }
        for segment in timeline.segments(samples, gapThreshold: gapThreshold) {
            guard let first = segment.first, let last = segment.last,
                  timestamp >= first.timestamp, timestamp <= last.timestamp else { continue }
            return segment.min { abs($0.timestamp - timestamp) < abs($1.timestamp - timestamp) }
        }
        return nil
    }

    private static func averageMicroseconds(iterations: Int, _ body: () -> Void) -> Double {
        body()  // Warm caches the way a running animation already has them.
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for _ in 0..<iterations { body() }
        }
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        return seconds / Double(iterations) * 1_000_000
    }

    // MARK: Chart inspection

    @Test func binarySearchInspectionMatchesTheLinearScan() {
        let samples = Self.history(count: 600)
        let timeline = TimelineWindow(end: samples[540].timestamp, duration: 420)
        var probes: [TimeInterval] = [.nan, .infinity, timeline.start - 1, timeline.end + 1]
        for sample in samples {
            probes += [sample.timestamp, sample.timestamp + 0.25, sample.timestamp + 0.5,
                       sample.timestamp + 0.75, sample.timestamp + 3.5]
        }
        for probe in probes {
            let expected = Self.linearSample(at: probe, samples: samples, timeline: timeline, gapThreshold: 3)
            let actual = ChartInspection.sample(at: probe, samples: samples, timeline: timeline, gapThreshold: 3)
            #expect(actual == expected, "probe \(probe)")
        }
    }

    @Test func nearestLookupMatchesTheLinearMinimum() {
        let samples = Self.history(count: 400)
        var probe = samples[0].timestamp - 5
        while probe < samples[samples.count - 1].timestamp + 5 {
            let expected = samples.min { abs($0.timestamp - probe) < abs($1.timestamp - probe) }
            #expect(ChartInspection.nearest(to: probe, in: samples) == expected, "probe \(probe)")
            probe += 0.25
        }
        #expect(ChartInspection.nearest(to: 1, in: [MetricSample]()) == nil)
    }

    @Test func inspectionLookupStaysLogarithmic() {
        let samples = Self.history(count: 20_000)
        let timeline = TimelineWindow(end: samples[samples.count - 1].timestamp, duration: 30_000)
        var probe = timeline.start
        let binary = Self.averageMicroseconds(iterations: 2_000) {
            probe = probe >= timeline.end ? timeline.start : probe + 7.3
            _ = ChartInspection.sample(at: probe, samples: samples, timeline: timeline, gapThreshold: 3)
        }
        let linear = Self.averageMicroseconds(iterations: 50) {
            probe = probe >= timeline.end ? timeline.start : probe + 7.3
            _ = Self.linearSample(at: probe, samples: samples, timeline: timeline, gapThreshold: 3)
        }
        print("Track3 inspection over 20k samples: binary \(String(format: "%.2f", binary)) µs, linear \(String(format: "%.1f", linear)) µs")
        #expect(binary < 50)
        #expect(binary * 10 < linear)
    }

    // MARK: Status renderer

    @Test func statusImagesRenderAtTheBackingScale() throws {
        let renderer = StatusImageRenderer()
        renderer.scale = 2
        let plan = Self.plan(label: "42%")
        let image = renderer.image(for: plan)
        let geometry = renderer.geometry(for: plan)
        #expect(image.size == geometry.size)
        #expect(geometry.size.height == StatusImageRenderer.height)
        let pixels = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(pixels.height == Int(StatusImageRenderer.height * 2))
        #expect(pixels.width == Int((geometry.size.width * 2).rounded(.up)))

        renderer.scale = 1
        let single = try #require(renderer.image(for: plan).cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(single.height == Int(StatusImageRenderer.height))
    }

    @Test func rollEndpointsMatchTheStaticReadout() throws {
        let renderer = StatusImageRenderer()
        let old = Self.plan(label: "41%")
        let new = Self.plan(label: "42%")
        let geometry = renderer.geometry(for: new, comparing: old)
        let base = try #require(renderer.baseLayer(for: new, geometry: geometry))
        let settled = renderer.rollFrame(base: base, geometry: geometry, from: "41", to: "42",
                                         oldColor: old.color, newColor: new.color, progress: 1, travel: 9)
        // The settled frame blits the base layer 1:1 and draws the same digit columns,
        // so it may differ from a direct redraw by compositing rounding only.
        #expect(try Self.maximumChannelDifference(settled, renderer.image(for: new)) <= 2)
    }

    @Test func crossfadeEndpointsMatchTheirImages() throws {
        let renderer = StatusImageRenderer()
        let old = renderer.image(for: Self.plan(label: "41%"))
        let new = renderer.image(for: Self.plan(label: "42%", color: .systemOrange))
        #expect(try Self.maximumChannelDifference(renderer.crossfadeFrame(from: old, to: new, progress: 0), old) <= 1)
        #expect(try Self.maximumChannelDifference(renderer.crossfadeFrame(from: old, to: new, progress: 1), new) <= 1)
    }

    /// Largest per-channel difference, in 8-bit steps, between two same-size images.
    private static func maximumChannelDifference(_ lhs: NSImage, _ rhs: NSImage) throws -> Int {
        let a = NSBitmapImageRep(cgImage: try #require(lhs.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        let b = NSBitmapImageRep(cgImage: try #require(rhs.cgImage(forProposedRect: nil, context: nil, hints: nil)))
        try #require(a.pixelsWide == b.pixelsWide && a.pixelsHigh == b.pixelsHigh)
        var maximum = 0
        for y in 0..<a.pixelsHigh {
            for x in 0..<a.pixelsWide {
                guard let p = a.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      let q = b.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                for delta in [p.redComponent - q.redComponent, p.greenComponent - q.greenComponent,
                              p.blueComponent - q.blueComponent, p.alphaComponent - q.alphaComponent] {
                    maximum = max(maximum, Int((abs(delta) * 255).rounded()))
                }
            }
        }
        return maximum
    }

    @Test func animationFramesStayWithinTheFrameBudget() throws {
        let renderer = StatusImageRenderer()
        renderer.scale = 2
        let old = Self.plan(label: "41%")
        let new = Self.plan(label: "42%", color: .systemOrange)
        let geometry = renderer.geometry(for: new, comparing: old)
        let base = try #require(renderer.baseLayer(for: new, geometry: geometry))
        let highlight = try #require(renderer.shimmerHighlight(for: new, geometry: geometry))
        let oldImage = renderer.image(for: old)
        let newImage = renderer.image(for: new)

        var progress: CGFloat = 0
        func advance() -> CGFloat {
            progress = progress >= 1 ? 0 : progress + 1 / 64
            return progress
        }
        let roll = Self.averageMicroseconds(iterations: 300) {
            _ = renderer.rollFrame(base: base, geometry: geometry, from: "41", to: "42",
                                   oldColor: old.color, newColor: new.color, progress: advance(), travel: 9)
        }
        let crossfade = Self.averageMicroseconds(iterations: 300) {
            _ = renderer.crossfadeFrame(from: oldImage, to: newImage, progress: advance())
        }
        let shimmer = Self.averageMicroseconds(iterations: 300) {
            _ = renderer.shimmerFrame(base: newImage, highlight: highlight, geometry: geometry, progress: advance())
        }
        let full = Self.averageMicroseconds(iterations: 300) {
            _ = renderer.image(for: new)
        }
        print("Track3 status frames (µs): roll \(Self.format(roll)), crossfade \(Self.format(crossfade)), shimmer \(Self.format(shimmer)), full image \(Self.format(full))")
        // A 120 Hz frame is 8.3 ms; every animation frame must stay far below it.
        #expect(roll < 2_000)
        #expect(crossfade < 2_000)
        #expect(shimmer < 2_000)
        #expect(full < 4_000)
    }

    private static func format(_ microseconds: Double) -> String {
        String(format: "%.1f", microseconds)
    }
}
