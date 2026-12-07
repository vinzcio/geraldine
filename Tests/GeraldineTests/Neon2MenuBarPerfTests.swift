import AppKit
import SwiftUI
import Testing
@testable import Geraldine

@MainActor
struct Neon2MenuBarPerfTests {
    private static let end: TimeInterval = 20_000

    private static func plan(label: String, widthSample: String = "100%",
                             color: NSColor = .systemGreen) -> StatusPlan {
        let samples = (0..<60).map { i in
            StatusRenderSignature.Sample(timestamp: end - Double(59 - i),
                                         value: 0.4 + 0.3 * sin(Double(i) / 5))
        }
        return StatusPlan(kind: .cpu, samples: samples, timelineDuration: 60, timelineEnd: end,
                          label: label, widthSample: widthSample, color: color,
                          animationValue: nil, domain: 0...1)
    }

    private static func rgbaBytes(_ image: NSImage) throws -> (width: Int, height: Int, bytes: [UInt8]) {
        let cg = try #require(image.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let width = cg.width
        let height = cg.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        let ctx = try #require(CGContext(data: &bytes, width: width, height: height,
                                         bitsPerComponent: 8, bytesPerRow: width * 4,
                                         space: space, bitmapInfo: info))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        return (width, height, bytes)
    }

    private static func maxDiff(_ lhs: NSImage, _ rhs: NSImage) throws -> Int {
        let a = try rgbaBytes(lhs)
        let b = try rgbaBytes(rhs)
        try #require(a.width == b.width && a.height == b.height)
        var peak = 0
        for i in a.bytes.indices {
            peak = max(peak, abs(Int(a.bytes[i]) - Int(b.bytes[i])))
        }
        return peak
    }

    @Test func reusableBitmapContextNeverMutatesRetainedFrames() throws {
        let renderer = StatusImageRenderer()
        renderer.scale = 2
        let p1 = Self.plan(label: "41%", color: .systemGreen)
        let p2 = Self.plan(label: "88%", color: .systemOrange)
        let g = renderer.geometry(for: p2, comparing: p1)
        let base = try #require(renderer.baseLayer(for: p2, geometry: g))
        let highlight = try #require(renderer.shimmerHighlight(for: p2, geometry: g))

        let img1 = renderer.image(for: p1)
        let img1Before = try Self.rgbaBytes(img1).bytes
        let img2 = renderer.image(for: p2)
        #expect(try Self.rgbaBytes(img1).bytes == img1Before)
        #expect(try Self.maxDiff(img1, img2) > 20)

        let cf1 = renderer.crossfadeFrame(from: img1, to: img2, progress: 0.25)
        let cf1Before = try Self.rgbaBytes(cf1).bytes
        _ = renderer.crossfadeFrame(from: img1, to: img2, progress: 0.75)
        #expect(try Self.rgbaBytes(cf1).bytes == cf1Before)

        let roll1 = renderer.rollFrame(base: base, geometry: g, from: "41", to: "88",
                                       oldColor: p1.color, newColor: p2.color, progress: 0.3, travel: 9)
        let roll1Before = try Self.rgbaBytes(roll1).bytes
        _ = renderer.rollFrame(base: base, geometry: g, from: "41", to: "88",
                               oldColor: p1.color, newColor: p2.color, progress: 0.8, travel: 9)
        #expect(try Self.rgbaBytes(roll1).bytes == roll1Before)

        let shim1 = renderer.shimmerFrame(base: img2, highlight: highlight, geometry: g, progress: 0.4)
        let shim1Before = try Self.rgbaBytes(shim1).bytes
        _ = renderer.shimmerFrame(base: img2, highlight: highlight, geometry: g, progress: 0.6)
        #expect(try Self.rgbaBytes(shim1).bytes == shim1Before)
    }

    @Test func crossfadeCopyFastPathMatchesClearedSourceOverReference() throws {
        let renderer = StatusImageRenderer()
        renderer.scale = 2
        let old = renderer.image(for: Self.plan(label: "41%", color: .systemGreen))
        let new = renderer.image(for: Self.plan(label: "42%", color: .systemOrange))
        let oldCG = try #require(old.cgImage(forProposedRect: nil, context: nil, hints: nil))
        let newCG = try #require(new.cgImage(forProposedRect: nil, context: nil, hints: nil))

        // Exact same-size endpoint identity fast returns.
        #expect(renderer.crossfadeFrame(from: old, to: new, progress: 0) === old)
        #expect(renderer.crossfadeFrame(from: old, to: new, progress: 1) === new)

        // Dirty the reusable buffer first so a missing clear would leak visibly.
        _ = renderer.image(for: Self.plan(label: "99%", color: .systemRed))

        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        for progress: CGFloat in [0.15, 0.5, 0.85] {
            let actual = renderer.crossfadeFrame(from: old, to: new, progress: progress)
            let refCtx = try #require(CGContext(data: nil, width: newCG.width, height: newCG.height,
                                                bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info))
            refCtx.scaleBy(x: 2, y: 2)
            refCtx.interpolationQuality = .none
            refCtx.setShouldAntialias(false)
            refCtx.setAlpha(1 - progress)
            refCtx.draw(oldCG, in: CGRect(origin: .zero, size: new.size))
            refCtx.setAlpha(progress)
            refCtx.draw(newCG, in: CGRect(origin: .zero, size: new.size))
            let reference = NSImage(cgImage: try #require(refCtx.makeImage()), size: new.size)
            #expect(try Self.maxDiff(actual, reference) <= 1, "progress \(progress)")
        }

        // Different-width crossfade falls back to centered clear + composite.
        let wide = renderer.image(for: Self.plan(label: "↓123.45M", widthSample: "↓8888.88M", color: .systemBlue))
        let mixed = renderer.crossfadeFrame(from: old, to: wide, progress: 0.5)
        #expect(mixed.size == wide.size)
    }

    @Test func shimmerSkipsOffNumberBandAndHighlightsMidSweep() throws {
        let renderer = StatusImageRenderer()
        renderer.scale = 2
        let p = Self.plan(label: "42%", color: .systemOrange)
        let g = renderer.geometry(for: p)
        let base = renderer.image(for: p)
        let highlight = try #require(renderer.shimmerHighlight(for: p, geometry: g))

        #expect(renderer.shimmerFrame(base: base, highlight: highlight, geometry: g, progress: -0.5) === base)
        #expect(renderer.shimmerFrame(base: base, highlight: highlight, geometry: g, progress: 1.5) === base)
        let mid = renderer.shimmerFrame(base: base, highlight: highlight, geometry: g, progress: 0.5)
        #expect(try Self.maxDiff(mid, base) > 10)
    }

    @Test func cgImageRingCacheHoldsWeakReferencesAndWrapsCleanly() {
        let renderer = StatusImageRenderer()
        weak var released: NSImage?
        autoreleasepool {
            let ephemeral = renderer.image(for: Self.plan(label: "11%"))
            released = ephemeral
            let other = renderer.image(for: Self.plan(label: "22%"))
            _ = renderer.crossfadeFrame(from: ephemeral, to: other, progress: 0.5)
        }
        #expect(released == nil)

        let images = (0..<6).map { renderer.image(for: Self.plan(label: "\($0)0%")) }
        for i in 0..<(images.count - 1) {
            _ = renderer.crossfadeFrame(from: images[i], to: images[i + 1], progress: 0.5)
        }
        renderer.invalidateResolvedColors()
        let postInvalidate = renderer.crossfadeFrame(from: images[0], to: images[1], progress: 0.5)
        #expect(postInvalidate.size == images[1].size)
    }

    @Test func singlePassNetworkThroughputStatsMatchesExactValues() {
        let empty = NetworkThroughputStats(samples: [], currentDown: .nan, currentUp: -10)
        #expect(empty == NetworkThroughputStats(samples: [], currentDown: .infinity, currentUp: 0))
        #expect(!empty.hasSamples && empty.peakDown == 0 && empty.averageUp == 0)

        let single = NetworkThroughputStats(samples: [NetworkSample(timestamp: 1, down: 100, up: 40)],
                                            currentDown: 100, currentUp: 40)
        #expect(!single.hasSamples && single.peakDown == 100 && single.averageDown == 100)

        let samples = [
            NetworkSample(timestamp: 1, down: 10, up: 5),
            NetworkSample(timestamp: 2, down: 50, up: 15),
            NetworkSample(timestamp: 3, down: 30, up: 25)
        ]
        let stats = NetworkThroughputStats(samples: samples, currentDown: 30, currentUp: 25)
        #expect(stats.hasSamples)
        #expect(stats.peakDown == 50 && stats.peakUp == 25)
        #expect(stats.averageDown == 30 && stats.averageUp == 15)
        #expect(stats != single)
    }

    @Test func widgetGridMetricsAndPackingLayoutPreserveExactGeometry() {
        #expect(WidgetGridMetrics.spacing == 8)
        #expect(WidgetGridMetrics.unitHeight == 132)
        #expect(WidgetGridMetrics.compactBreakpoint == 520)
        #expect(WidgetGridMetrics.height(of: []) == 0)

        let layoutView = WidgetPackingLayout {
            Color.red.frame(height: 132)
            Color.blue.frame(height: 132)
            Color.green.frame(height: 132)
            Color.orange.frame(height: 132)
        }
        .frame(width: 608)
        let renderer = ImageRenderer(content: layoutView)
        renderer.scale = 1
        #expect(renderer.cgImage?.height == Int(WidgetGridMetrics.unitHeight))
    }

    @Test func aiUsageTileKeepsAllClaudeWindowsUntruncated() throws {
        let now = Date(timeIntervalSince1970: 1_791_806_400)
        func makeSnapshot(fiveHourUsed: Double) -> AIUsageSnapshot {
            AIUsageSnapshot(
                provider: .claude, status: .ready, plan: "Max",
                windows: [
                    AIUsageWindow(id: "seven_day", title: "All models", usedPercent: 30,
                                  resetsAt: now.addingTimeInterval(72_000)),
                    AIUsageWindow(id: "seven_day_fable", title: "Fable", usedPercent: 10,
                                  resetsAt: now.addingTimeInterval(72_000)),
                    AIUsageWindow(id: "five_hour", title: "5-hour", usedPercent: fiveHourUsed,
                                  resetsAt: now.addingTimeInterval(3600))
                ],
                fetchedAt: now, sourceLabel: nil
            )
        }
        let tileA = AIUsageTile(identity: .init(.claude), size: .small, snapshot: makeSnapshot(fiveHourUsed: 20),
                                tileName: "Claude", displayName: "Claude", now: now)
        let tileB = AIUsageTile(identity: .init(.claude), size: .small, snapshot: makeSnapshot(fiveHourUsed: 85),
                                tileName: "Claude", displayName: "Claude", now: now)
        for expected in ["Weekly · All models", "Weekly · Fable", "5-hour session"] {
            #expect(tileA.helpText.contains(expected), "missing \(expected)")
            #expect(tileA.accessibilityText.contains(expected), "missing \(expected)")
        }
        // Renders without AppState or AIUsageMonitor injected, and changing the 3rd window
        // must change the rendered pixels (proving ForEach(bars) is not truncated to 2).
        let imgA = try #require(ImageRenderer(content: tileA.frame(width: 146, height: 132)).nsImage)
        let imgB = try #require(ImageRenderer(content: tileB.frame(width: 146, height: 132)).nsImage)
        #expect(try Self.maxDiff(imgA, imgB) > 10)
    }

    @Test func widgetLayoutDefaultsPreserveProviderOrderAndSinglePassMenuBarKind() throws {
        let defaultProviders = WidgetLayoutStore.defaults.compactMap { item -> AICodingProvider? in
            if case .aiUsage(let identity) = item.kind { return identity.provider }
            return nil
        }
        #expect(defaultProviders == [.codex, .claude, .cursor, .grok, .antigravity, .opencode, .pi, .muse])

        let suite = "Neon2MenuBarPerfTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WidgetLayoutStore(defaults: defaults)
        store.replaceItems([
            WidgetItem(.keepAwake, .large, isShown: true),
            WidgetItem(.battery, .small, isShown: true),
            WidgetItem(.gpu, .medium, isShown: false),
            WidgetItem(.memory, .small, isShown: true)
        ])
        #expect(store.menuBarKind(hasBattery: true) == .battery)
        #expect(store.menuBarKind(hasBattery: false) == .memory)
    }
}
