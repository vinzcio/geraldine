import AppKit
import SwiftUI

/// Everything that changes the pixels of the status item. Monitor publishes
/// arrive several times per second (CPU, memory, network, GPU, thermal); when
/// only a hidden metric moved, the existing image is already correct and the
/// redraw can be skipped.
struct StatusRenderSignature: Equatable {
    struct Sample: Equatable {
        var timestamp: TimeInterval
        var value: Double
        var sessionID: UUID? = nil
    }

    var kind: String
    var sourceID: UInt64?
    var label: String
    var widthSample: String
    var glyph: String?
    var colorToken: String
    var samples: [Sample]
    var domainLower: Double?
    var domainUpper: Double?
    var showsLatestEndpoint: Bool
    var timelineEnd: TimeInterval?

    init(
        kind: String,
        sourceID: UInt64? = nil,
        label: String,
        widthSample: String,
        glyph: String? = nil,
        colorToken: String,
        samples: [Sample] = [],
        domain: ClosedRange<Double>? = nil,
        showsLatestEndpoint: Bool = true,
        timelineEnd: TimeInterval? = nil
    ) {
        self.kind = kind
        self.sourceID = sourceID
        self.label = label
        self.widthSample = widthSample
        self.glyph = glyph
        self.colorToken = colorToken
        self.samples = samples
        self.domainLower = domain?.lowerBound
        self.domainUpper = domain?.upperBound
        self.showsLatestEndpoint = showsLatestEndpoint
        self.timelineEnd = timelineEnd
    }
}

/// The status plan stores its chart in signature form, so building the per-tick
/// signature shares the array instead of copying every sample a second time.
extension StatusRenderSignature.Sample: TimelineSample {}

/// A signature is reusable only after its final image reaches the current
/// status button. Replacing the button or interrupting a render invalidates it.
struct StatusRenderCache {
    private var renderedSignature: StatusRenderSignature?

    func canReuse(_ signature: StatusRenderSignature, hasImage: Bool) -> Bool {
        hasImage && renderedSignature == signature
    }

    mutating func record(_ signature: StatusRenderSignature) {
        renderedSignature = signature
    }

    mutating func invalidate() {
        renderedSignature = nil
    }
}

// MARK: - Status image model

/// Everything one status-item image paints.
struct StatusPlan {
    var kind: MetricKind
    var sourceID: UInt64? = nil
    var samples: [StatusRenderSignature.Sample]? = nil
    var fallbackSeries: [Double]? = nil
    var timelineDuration: TimeInterval = 60
    var timelineEnd: TimeInterval = Date().timeIntervalSinceReferenceDate
    var timelineMaximumCount: Int? = nil
    /// SF Symbol name for slow metrics.
    var glyph: String? = nil
    var label: String
    /// The widest value this metric can show; fixes the item width.
    var widthSample: String
    /// The value (number) color.
    var color: NSColor
    var animationValue: Double?
    /// Vertical sparkline gradient; nil derives one from `color`.
    var gradient: MetricGradientSpec? = nil
    var areaGradient: MetricGradientSpec? = nil
    var domain: ClosedRange<Double>? = nil
    var zeroBasedDynamicDomain = false
    var sampleColor: ((Double) -> NSColor)? = nil
    var showsLatestEndpoint = true

    var parts: StatusLabelParts { StatusLabelParts(label) }

    var signature: StatusRenderSignature {
        StatusRenderSignature(
            kind: kind.rawValue,
            sourceID: sourceID,
            label: label,
            widthSample: widthSample,
            glyph: glyph,
            colorToken: Self.colorToken(color),
            samples: samples ?? [],
            domain: domain,
            showsLatestEndpoint: showsLatestEndpoint,
            timelineEnd: samples?.isEmpty == false ? timelineEnd : nil
        )
    }

    static func colorToken(_ color: NSColor) -> String {
        guard let srgb = color.usingColorSpace(.sRGB) else { return color.description }
        return String(format: "%.4f,%.4f,%.4f,%.4f",
                      srgb.redComponent, srgb.greenComponent,
                      srgb.blueComponent, srgb.alphaComponent)
    }
}

/// A readout split around its number: "↓" + "12.34" + "M", "" + "42" + "%".
struct StatusLabelParts: Equatable {
    var prefix = ""
    var number = ""
    var suffix = ""

    init(_ label: String) {
        guard let numberStart = label.firstIndex(where: \.isNumber) else {
            suffix = label
            return
        }
        var numberEnd = numberStart
        while numberEnd < label.endIndex,
              label[numberEnd].isNumber || label[numberEnd] == "." || label[numberEnd] == "," {
            numberEnd = label.index(after: numberEnd)
        }
        prefix = String(label[..<numberStart])
        number = String(label[numberStart..<numberEnd])
        suffix = String(label[numberEnd...])
    }

    /// Right-aligns `text` into `count` digit columns, padding the leading edge.
    static func columns(_ text: String, count: Int) -> [Character?] {
        Array(repeating: nil, count: max(0, count - text.count)) + text.map(Optional.some)
    }

    static func hasDigitChange(from oldNumber: String, to newNumber: String) -> Bool {
        let count = max(oldNumber.count, newNumber.count)
        let old = columns(oldNumber, count: count)
        let new = columns(newNumber, count: count)
        return (0..<count).contains { index in
            old[index] != new[index] && (old[index]?.isNumber == true || new[index]?.isNumber == true)
        }
    }
}

struct StatusGeometry {
    var size: NSSize
    var leadingWidth: CGFloat
    var valueOriginX: CGFloat
    var samplePrefixWidth: CGFloat
    var numberColumnWidths: [CGFloat]
    var numberColumnOrigins: [CGFloat]

    var height: CGFloat { size.height }
    var numberOriginX: CGFloat { valueOriginX + samplePrefixWidth }
    var numberWidth: CGFloat { numberColumnWidths.reduce(0, +) }
    var suffixOriginX: CGFloat { numberOriginX + numberWidth }

    func numberClipRect(at index: Int) -> CGRect {
        let origin = index < numberColumnOrigins.count ? numberColumnOrigins[index] : 0
        let width = index < numberColumnWidths.count ? numberColumnWidths[index] : 0
        return CGRect(x: numberOriginX + origin - 1, y: 0, width: max(1, width + 2), height: height)
    }
}

// MARK: - Status image renderer

/// Draws status-item images straight into backing-scale CoreGraphics bitmaps (no
/// `NSImage.lockFocus`). Text metrics, resolved gradients, and tinted symbols are
/// cached, so an animation frame is a base-image blit plus the few glyphs that move.
@MainActor
final class StatusImageRenderer {
    static let height: CGFloat = 16
    static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let gradientOptions: CGGradientDrawingOptions = [.drawsBeforeStartLocation,
                                                                    .drawsAfterEndLocation]

    /// Pixels per point of the display the status item sits on.
    var scale: CGFloat = 2

    private struct GradientKey: Hashable {
        let colors: [Color]
        let locations: [CGFloat]
    }

    /// Sizes depend only on the fixed font, so they outlive appearance changes.
    private var textSizes: [String: NSSize] = [:]
    private var gradients: [GradientKey: CGGradient] = [:]
    private var symbols: [String: NSImage] = [:]

    /// Gradients and symbols hold dynamic colors resolved for one appearance.
    func invalidateResolvedColors() {
        gradients.removeAll()
        symbols.removeAll()
    }

    func geometry(for plan: StatusPlan, comparing oldPlan: StatusPlan? = nil) -> StatusGeometry {
        let sample = StatusLabelParts(plan.widthSample)
        let columnCount = max(sample.number.count, plan.parts.number.count,
                              oldPlan?.parts.number.count ?? 0)
        let widths = StatusLabelParts.columns(sample.number, count: columnCount).map { character in
            textWidth(String(character ?? "8"))
        }
        var origins: [CGFloat] = []
        var numberWidth: CGFloat = 0
        for width in widths {
            origins.append(numberWidth)
            numberWidth += width
        }
        let prefixWidth = textWidth(sample.prefix)
        let valueWidth = prefixWidth + numberWidth + textWidth(sample.suffix)
        let hasSparkline = plan.samples != nil || plan.fallbackSeries != nil
        let leadingWidth: CGFloat = hasSparkline ? 22 : (plan.glyph != nil ? 14 : 0)
        let gap: CGFloat = (leadingWidth > 0 && valueWidth > 0) ? 4 : 0
        return StatusGeometry(
            size: NSSize(width: max(12, leadingWidth + gap + valueWidth), height: Self.height),
            leadingWidth: leadingWidth,
            valueOriginX: leadingWidth + gap,
            samplePrefixWidth: prefixWidth,
            numberColumnWidths: widths,
            numberColumnOrigins: origins
        )
    }

    // MARK: Images and frames

    func image(for plan: StatusPlan) -> NSImage {
        let geometry = self.geometry(for: plan)
        return image(size: geometry.size) { ctx in
            drawBase(plan, geometry: geometry, includeNumber: true, in: ctx)
        }
    }

    /// The layers that hold still during a digit roll: chart, glyph, prefix, suffix.
    func baseLayer(for plan: StatusPlan, geometry: StatusGeometry) -> CGImage? {
        bitmap(size: geometry.size) { ctx in
            drawBase(plan, geometry: geometry, includeNumber: false, in: ctx)
        }
    }

    /// The plan's number in the shimmer's highlight color, clipped per column exactly
    /// as the readout itself is. Frames composite it at the band's alpha.
    func shimmerHighlight(for plan: StatusPlan, geometry: StatusGeometry) -> CGImage? {
        let number = plan.parts.number
        guard !number.isEmpty else { return nil }
        let highlight = plan.color.blended(withFraction: 0.72, of: .white) ?? .white
        return bitmap(size: geometry.size) { _ in
            drawNumber(number, color: highlight, geometry: geometry)
        }
    }

    /// Blits the cached base 1:1 (no resampling), then draws only the rolling digit
    /// columns on top — identical to redrawing the whole readout each frame.
    func rollFrame(base: CGImage, geometry: StatusGeometry, from oldNumber: String, to newNumber: String,
                   oldColor: NSColor, newColor: NSColor, progress: CGFloat, travel: CGFloat) -> NSImage {
        image(size: geometry.size) { ctx in
            ctx.interpolationQuality = .none
            ctx.draw(base, in: CGRect(origin: .zero, size: geometry.size))
            let count = geometry.numberColumnWidths.count
            let old = StatusLabelParts.columns(oldNumber, count: count)
            let new = StatusLabelParts.columns(newNumber, count: count)
            for index in 0..<count {
                let oldCharacter = old[index]
                let newCharacter = new[index]
                if oldCharacter == newCharacter {
                    if let newCharacter {
                        drawCharacter(newCharacter, at: index, color: newColor, alpha: 1, geometry: geometry)
                    }
                } else if let oldCharacter, let newCharacter, oldCharacter.isNumber, newCharacter.isNumber {
                    drawCharacter(oldCharacter, at: index, color: oldColor, alpha: 1 - progress,
                                  yOffset: travel * progress, geometry: geometry)
                    drawCharacter(newCharacter, at: index, color: newColor, alpha: progress,
                                  yOffset: -travel * (1 - progress), geometry: geometry)
                } else if let oldCharacter, oldCharacter.isNumber, newCharacter == nil {
                    drawCharacter(oldCharacter, at: index, color: oldColor, alpha: 1 - progress,
                                  yOffset: travel * progress, geometry: geometry)
                } else if oldCharacter == nil, let newCharacter, newCharacter.isNumber {
                    drawCharacter(newCharacter, at: index, color: newColor, alpha: progress,
                                  yOffset: -travel * (1 - progress), geometry: geometry)
                } else if let newCharacter {
                    drawCharacter(newCharacter, at: index, color: newColor, alpha: 1, geometry: geometry)
                }
            }
        }
    }

    /// Composites the two finished images straight through CoreGraphics; the old one
    /// stays centered at its own size when the item width changes.
    func crossfadeFrame(from oldImage: NSImage, to newImage: NSImage, progress: CGFloat) -> NSImage {
        let size = newImage.size
        return image(size: size, appKitDrawing: false) { ctx in
            ctx.interpolationQuality = .high
            let oldRect = NSRect(x: (size.width - oldImage.size.width) / 2,
                                 y: (size.height - oldImage.size.height) / 2,
                                 width: oldImage.size.width,
                                 height: oldImage.size.height)
            Self.draw(oldImage, in: oldRect, alpha: 1 - progress, ctx: ctx)
            Self.draw(newImage, in: NSRect(origin: .zero, size: size), alpha: progress, ctx: ctx)
        }
    }

    /// A soft band of nine alpha slices sweeps left to right across the number.
    func shimmerFrame(base: NSImage, highlight: CGImage, geometry: StatusGeometry, progress: CGFloat) -> NSImage {
        image(size: geometry.size, appKitDrawing: false) { ctx in
            ctx.interpolationQuality = .none
            Self.draw(base, in: NSRect(origin: .zero, size: base.size), alpha: 1, ctx: ctx)
            let bandWidth = max(6, min(12, geometry.numberWidth * 0.55))
            let travel = geometry.numberWidth + bandWidth * 2
            let bandStart = geometry.numberOriginX - bandWidth + travel * progress
            let sliceCount = 9
            let sliceWidth = bandWidth / CGFloat(sliceCount)
            for slice in 0..<sliceCount {
                let position = (CGFloat(slice) + 0.5) / CGFloat(sliceCount)
                ctx.saveGState()
                ctx.clip(to: CGRect(x: bandStart + CGFloat(slice) * sliceWidth, y: 0,
                                    width: sliceWidth + 0.5, height: geometry.height))
                ctx.setAlpha(sin(position * .pi) * 0.82)
                ctx.draw(highlight, in: CGRect(origin: .zero, size: geometry.size))
                ctx.restoreGState()
            }
        }
    }

    // MARK: Bitmaps

    /// Renderer images are CGImage-backed, so this is a plain blit; anything else
    /// falls back to AppKit drawing into the same context.
    private static func draw(_ image: NSImage, in rect: NSRect, alpha: CGFloat, ctx: CGContext) {
        guard alpha > 0 else { return }
        if let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) {
            ctx.saveGState()
            ctx.setAlpha(alpha)
            ctx.draw(cgImage, in: rect)
            ctx.restoreGState()
        } else {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    /// `appKitDrawing` installs the context as AppKit's current one, which text and
    /// symbol drawing need; pure CoreGraphics composites skip that setup.
    private func bitmap(size: NSSize, appKitDrawing: Bool = true, _ draw: (CGContext) -> Void) -> CGImage? {
        let width = max(1, Int((size.width * scale).rounded(.up)))
        let height = max(1, Int((size.height * scale).rounded(.up)))
        guard let ctx = CGContext(data: nil, width: width, height: height,
                                  bitsPerComponent: 8, bytesPerRow: 0, space: Self.colorSpace,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                    | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.scaleBy(x: scale, y: scale)
        if appKitDrawing {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            draw(ctx)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            draw(ctx)
        }
        return ctx.makeImage()
    }

    private func image(size: NSSize, appKitDrawing: Bool = true, _ draw: (CGContext) -> Void) -> NSImage {
        guard let cgImage = bitmap(size: size, appKitDrawing: appKitDrawing, draw) else {
            return NSImage(size: size)
        }
        return NSImage(cgImage: cgImage, size: size)
    }

    // MARK: Text

    private func textSize(_ text: String) -> NSSize {
        if let cached = textSizes[text] { return cached }
        let size = (text as NSString).size(withAttributes: [.font: Self.font])
        if textSizes.count >= 256 { textSizes.removeAll(keepingCapacity: true) }
        textSizes[text] = size
        return size
    }

    private func textWidth(_ text: String) -> CGFloat {
        text.isEmpty ? 0 : ceil(textSize(text).width)
    }

    private func drawText(_ text: String, atX x: CGFloat, color: NSColor,
                          alpha: CGFloat = 1, yOffset: CGFloat = 0) {
        guard !text.isEmpty, alpha > 0 else { return }
        let size = textSize(text)
        (text as NSString).draw(at: NSPoint(x: x, y: (Self.height - size.height) / 2 + yOffset),
                                withAttributes: [.font: Self.font,
                                                 .foregroundColor: color.withAlphaComponent(alpha)])
    }

    private func drawNumber(_ number: String, color: NSColor, geometry: StatusGeometry) {
        let characters = StatusLabelParts.columns(number, count: geometry.numberColumnWidths.count)
        for (index, character) in characters.enumerated() {
            if let character {
                drawCharacter(character, at: index, color: color, alpha: 1, geometry: geometry)
            }
        }
    }

    /// One digit centered in its fixed column and clipped to it, so a rolling digit
    /// never paints over its neighbors.
    private func drawCharacter(_ character: Character, at index: Int, color: NSColor, alpha: CGFloat,
                               yOffset: CGFloat = 0, geometry: StatusGeometry) {
        guard index < geometry.numberColumnWidths.count, alpha > 0,
              let ctx = NSGraphicsContext.current?.cgContext else { return }
        let text = String(character)
        let x = geometry.numberOriginX + geometry.numberColumnOrigins[index]
            + max(0, (geometry.numberColumnWidths[index] - textWidth(text)) / 2)
        ctx.saveGState()
        ctx.clip(to: geometry.numberClipRect(at: index))
        drawText(text, atX: x, color: color, alpha: alpha, yOffset: yOffset)
        ctx.restoreGState()
    }

    // MARK: Layers

    private func drawBase(_ plan: StatusPlan, geometry: StatusGeometry, includeNumber: Bool, in ctx: CGContext) {
        drawLeading(plan, geometry: geometry, in: ctx)
        guard !plan.label.isEmpty else { return }
        let parts = plan.parts
        guard !parts.number.isEmpty else {
            // Text-only readouts ("N/A", "Offline") sit right-aligned in the value column.
            if includeNumber {
                let valueWidth = max(0, geometry.size.width - geometry.valueOriginX)
                drawText(plan.label,
                         atX: geometry.valueOriginX + max(0, valueWidth - textSize(plan.label).width),
                         color: plan.color)
            }
            return
        }
        if !parts.prefix.isEmpty {
            drawText(parts.prefix, atX: geometry.valueOriginX, color: plan.color)
        }
        if includeNumber {
            drawNumber(parts.number, color: plan.color, geometry: geometry)
        }
        if !parts.suffix.isEmpty {
            drawText(parts.suffix, atX: geometry.suffixOriginX, color: plan.color)
        }
    }

    private func drawLeading(_ plan: StatusPlan, geometry: StatusGeometry, in ctx: CGContext) {
        let rect = CGRect(x: 0, y: 1, width: geometry.leadingWidth, height: geometry.height - 2)
        if let samples = plan.samples {
            drawTimelineSparkline(samples, plan: plan, in: rect, ctx: ctx)
        } else if let series = plan.fallbackSeries {
            drawFallbackSparkline(series, plan: plan, in: rect, ctx: ctx)
        } else if let glyph = plan.glyph, let symbol = tintedSymbol(glyph, color: plan.color) {
            let size = symbol.size
            symbol.draw(in: NSRect(x: 0, y: (geometry.height - size.height) / 2,
                                   width: size.width, height: size.height))
        }
    }

    /// Every live chart plots against elapsed time. Metric histories keep their compact
    /// 60-second window; network keeps its five-minute window. Segments honor
    /// monitor-session boundaries, so persisted history never connects across an app
    /// restart even when the restart is quick.
    private func drawTimelineSparkline(_ samples: [StatusRenderSignature.Sample], plan: StatusPlan,
                                       in rect: CGRect, ctx: CGContext) {
        let timeline = TimelineWindow(end: plan.timelineEnd, duration: plan.timelineDuration)
        let visible = timeline.visible(samples)
        guard !visible.isEmpty else { return }
        let normalize = Self.normalizer(visible.map(\.value), domain: plan.domain,
                                        zeroBased: plan.zeroBasedDynamicDomain)
        func point(_ sample: StatusRenderSignature.Sample) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * CGFloat(timeline.fraction(for: sample.timestamp)),
                    y: rect.minY + rect.height * normalize(sample.value))
        }
        let segments = TimelineChartRendering.segments(
            samples: visible,
            timeline: timeline,
            gapThreshold: SystemMonitor.chartSampleGapThreshold,
            maximumPointCount: plan.timelineMaximumCount
        )
        guard !segments.isEmpty else { return }
        fillAndStroke(segments.filter { $0.count >= 2 }.map { $0.map(point) }, plan: plan, in: rect, ctx: ctx)

        func dot(_ sample: StatusRenderSignature.Sample) {
            let center = point(sample)
            ctx.setFillColor((plan.sampleColor?(sample.value) ?? plan.color).cgColor)
            ctx.fillEllipse(in: CGRect(x: center.x - 1.5, y: center.y - 1.5, width: 3, height: 3))
        }
        // A fresh monitor session starts with one point. Keep that real observation
        // visible as a dot while waiting for the next sample rather than silently
        // presenting the previous session's line as the current one.
        for (index, segment) in segments.enumerated() where segment.count == 1 {
            if index == segments.count - 1, !plan.showsLatestEndpoint { continue }
            dot(segment[0])
        }
        // The endpoint is the visual contract for the adjacent number. Multi-point
        // series need the same state-colored dot that singleton series already get.
        if plan.showsLatestEndpoint, let latest = segments.last, latest.count >= 2, let sample = latest.last {
            dot(sample)
        }
    }

    /// The unavailable-sensor placeholder: a count-spaced wave in the same style.
    private func drawFallbackSparkline(_ series: [Double], plan: StatusPlan, in rect: CGRect, ctx: CGContext) {
        let values = series.count >= 2
            ? Array(series.suffix(60))
            : (series.isEmpty ? [0, 0] : [series[0], series[0]])
        let normalize = Self.normalizer(values, domain: plan.domain, zeroBased: false)
        let points = values.enumerated().map { index, value in
            CGPoint(x: rect.minX + rect.width * CGFloat(index) / CGFloat(values.count - 1),
                    y: rect.minY + rect.height * normalize(value))
        }
        fillAndStroke([points], plan: plan, in: rect, ctx: ctx)
    }

    /// Maps a value into 0...1 of the chart height: a fixed domain when supplied, a
    /// zero-based one for throughput, otherwise the visible range padded by 18%.
    private static func normalizer(_ values: [Double], domain: ClosedRange<Double>?,
                                   zeroBased: Bool) -> (Double) -> CGFloat {
        let low: Double
        let span: Double
        if let domain {
            low = domain.lowerBound
            span = max(domain.upperBound - domain.lowerBound, 0.0001)
        } else if zeroBased {
            low = 0
            span = max(values.max() ?? 0, 1)
        } else {
            let lowest = values.min() ?? 0
            let highest = values.max() ?? 1
            let pad = max((highest - lowest) * 0.18, 0.0001)
            low = lowest - pad
            span = max((highest + pad) - low, 0.0001)
        }
        return { value in CGFloat(min(max((value - low) / span, 0), 1)) }
    }

    /// A filled, gradient sparkline: a soft area under each segment, then a 1.5 pt
    /// round stroke whose outline clips the same vertical gradient.
    private func fillAndStroke(_ segments: [[CGPoint]], plan: StatusPlan, in rect: CGRect, ctx: CGContext) {
        let line = CGMutablePath()
        let area = CGMutablePath()
        for points in segments {
            guard let first = points.first, let last = points.last else { continue }
            line.move(to: first)
            area.move(to: CGPoint(x: first.x, y: rect.minY))
            for point in points {
                line.addLine(to: point)
                area.addLine(to: point)
            }
            area.addLine(to: CGPoint(x: last.x, y: rect.minY))
            area.closeSubpath()
        }
        guard !line.isEmpty else { return }

        let lineGradient = plan.gradient ?? Self.twoStop(plan.color, plan.color)
        let areaGradient = plan.areaGradient ?? plan.gradient?.opacity(0.22)
            ?? Self.twoStop(plan.color.withAlphaComponent(0.32), plan.color.withAlphaComponent(0.03))
        let top = CGPoint(x: rect.midX, y: rect.maxY)
        let bottom = CGPoint(x: rect.midX, y: rect.minY)
        if let gradient = cgGradient(areaGradient) {
            ctx.saveGState()
            ctx.addPath(area)
            ctx.clip()
            ctx.drawLinearGradient(gradient, start: top, end: bottom, options: Self.gradientOptions)
            ctx.restoreGState()
        }
        if let gradient = cgGradient(lineGradient) {
            ctx.saveGState()
            ctx.addPath(line)
            ctx.setLineWidth(1.5)
            ctx.setLineCap(.round)
            ctx.setLineJoin(.round)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            ctx.drawLinearGradient(gradient, start: top, end: bottom, options: Self.gradientOptions)
            ctx.restoreGState()
        }
    }

    private static func twoStop(_ top: NSColor, _ bottom: NSColor) -> MetricGradientSpec {
        MetricGradientSpec(stops: [
            .init(color: Color(nsColor: top), location: 0),
            .init(color: Color(nsColor: bottom), location: 1)
        ])
    }

    private func cgGradient(_ spec: MetricGradientSpec) -> CGGradient? {
        let key = GradientKey(colors: spec.stops.map(\.color), locations: spec.stops.map(\.location))
        if let cached = gradients[key] { return cached }
        let resolved = spec.stops.compactMap { stop -> (color: CGColor, location: CGFloat)? in
            guard let color = NSColor(stop.color).usingColorSpace(.sRGB)?.cgColor else { return nil }
            return (color, stop.location)
        }
        guard let first = resolved.first else { return nil }
        let colors = resolved.count == 1 ? [first.color, first.color] : resolved.map { $0.color }
        let locations = resolved.count == 1 ? [CGFloat(0), CGFloat(1)] : resolved.map { $0.location }
        guard let gradient = CGGradient(colorsSpace: Self.colorSpace, colors: colors as CFArray,
                                        locations: locations) else { return nil }
        if gradients.count >= 32 { gradients.removeAll(keepingCapacity: true) }
        gradients[key] = gradient
        return gradient
    }

    private func tintedSymbol(_ name: String, color: NSColor) -> NSImage? {
        let key = name + "|" + StatusPlan.colorToken(color)
        if let cached = symbols[key] { return cached }
        guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let configuration = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = base.withSymbolConfiguration(configuration) ?? base
        image.isTemplate = false
        if symbols.count >= 16 { symbols.removeAll() }
        symbols[key] = image
        return image
    }
}
