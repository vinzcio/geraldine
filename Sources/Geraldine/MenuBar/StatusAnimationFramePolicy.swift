import AppKit
import SwiftUI

/// Everything that changes the pixels of the status item. Monitor publishes
/// arrive several times per second (CPU, memory, network, GPU, thermal); when
/// only a hidden metric moved, the existing image is already correct and the
/// redraw can be skipped.
struct StatusRenderSignature: Equatable {
    struct Sample: Equatable, TimelineSample {
        var timestamp: TimeInterval
        var value: Double
        var sessionID: UUID? = nil
    }

    var kind: String
    var sourceID: UInt64?
    var label, widthSample: String
    var glyph: String?
    var colorToken: String
    var samples: [Sample]
    var domainLower, domainUpper: Double?
    var showsLatestEndpoint: Bool
    var timelineEnd: TimeInterval?

    init(kind: String, sourceID: UInt64? = nil, label: String, widthSample: String,
         glyph: String? = nil, colorToken: String, samples: [Sample] = [],
         domain: ClosedRange<Double>? = nil, showsLatestEndpoint: Bool = true,
         timelineEnd: TimeInterval? = nil) {
        (self.kind, self.sourceID, self.label, self.widthSample) = (kind, sourceID, label, widthSample)
        (self.glyph, self.colorToken, self.samples) = (glyph, colorToken, samples)
        (self.domainLower, self.domainUpper) = (domain?.lowerBound, domain?.upperBound)
        (self.showsLatestEndpoint, self.timelineEnd) = (showsLatestEndpoint, timelineEnd)
    }
}

/// A signature is reusable only after its final image reaches the current
/// status button. Replacing the button or interrupting a render invalidates it.
struct StatusRenderCache {
    private var renderedSignature: StatusRenderSignature?
    func canReuse(_ signature: StatusRenderSignature, hasImage: Bool) -> Bool { hasImage && renderedSignature == signature }
    mutating func record(_ signature: StatusRenderSignature) { renderedSignature = signature }
    mutating func invalidate() { renderedSignature = nil }
}

/// Everything one status-item image paints.
struct StatusPlan {
    var kind: MetricKind
    var sourceID: UInt64? = nil
    /// Stored in signature form so building the per-tick signature shares the array.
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
        StatusRenderSignature(kind: kind.rawValue, sourceID: sourceID, label: label,
                              widthSample: widthSample, glyph: glyph, colorToken: Self.colorToken(color),
                              samples: samples ?? [], domain: domain,
                              showsLatestEndpoint: showsLatestEndpoint,
                              timelineEnd: samples?.isEmpty == false ? timelineEnd : nil)
    }

    static func colorToken(_ color: NSColor) -> String {
        guard let c = color.usingColorSpace(.sRGB) else { return color.description }
        return String(format: "%.4f,%.4f,%.4f,%.4f", c.redComponent, c.greenComponent, c.blueComponent, c.alphaComponent)
    }
}

/// A readout split around its number: "↓" + "12.34" + "M", "" + "42" + "%".
struct StatusLabelParts: Equatable {
    var prefix = "", number = "", suffix = ""

    init(_ label: String) {
        guard let start = label.firstIndex(where: \.isNumber) else {
            suffix = label
            return
        }
        var end = start
        while end < label.endIndex, label[end].isNumber || label[end] == "." || label[end] == "," {
            end = label.index(after: end)
        }
        (prefix, number, suffix) = (String(label[..<start]), String(label[start..<end]), String(label[end...]))
    }

    /// Right-aligns `text` into `count` digit columns, padding the leading edge.
    static func columns(_ text: String, count: Int) -> [Character?] {
        Array(repeating: nil, count: max(0, count - text.count)) + text.map(Optional.some)
    }

    fileprivate static func character(in text: String, columnCount: Int, at column: Int) -> Character? {
        let pad = max(0, columnCount - text.count)
        guard column >= pad else { return nil }
        return text[text.index(text.startIndex, offsetBy: column - pad)]
    }

    static func hasDigitChange(from oldNumber: String, to newNumber: String) -> Bool {
        let count = max(oldNumber.count, newNumber.count)
        return (0..<count).contains { index in
            let old = character(in: oldNumber, columnCount: count, at: index)
            let new = character(in: newNumber, columnCount: count, at: index)
            return old != new && (old?.isNumber == true || new?.isNumber == true)
        }
    }
}

struct StatusGeometry {
    var size: NSSize
    var leadingWidth, valueOriginX, samplePrefixWidth: CGFloat
    var numberColumnWidths, numberColumnOrigins: [CGFloat]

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

/// Draws status-item images straight into backing-scale CoreGraphics bitmaps (no
/// `NSImage.lockFocus`). Text metrics, resolved gradients, tinted symbols, a 4-slot
/// weak `NSImage -> CGImage` ring, and a COW `CGBitmapContext` are cached, so an
/// animation frame is a pixel-aligned base blit plus only the glyphs or slices that move.
@MainActor
final class StatusImageRenderer {
    static let height: CGFloat = 16
    static let font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
    private static let fontAttributes: [NSAttributedString.Key: Any] = [.font: font]
    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue
        | CGBitmapInfo.byteOrder32Little.rawValue
    private static let gradientOptions: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
    private static let shimmerAlphas: [CGFloat] = (0..<9).map { sin((CGFloat($0) + 0.5) / 9 * .pi) * 0.82 }

    /// Pixels per point of the display the status item sits on.
    var scale: CGFloat = 2

    private struct GradientKey: Hashable {
        let colors: [Color]
        let locations: [CGFloat]
    }
    private struct CachedCGImage {
        weak var image: NSImage?
        let cgImage: CGImage
    }
    /// CoreGraphics owns the backing store (`data: nil`), so `makeImage()` uses COW:
    /// released frames reuse memory in place while retained `CGImage`s remain immutable.
    private struct ReusableBitmap {
        let width, height: Int
        let scale: CGFloat
        let ctx: CGContext
        let nsContext: NSGraphicsContext
    }

    /// Sizes depend only on the fixed font, so they outlive appearance changes.
    private var textSizes: [String: NSSize] = [:]
    private var gradients: [GradientKey: CGGradient] = [:]
    private var symbols: [String: NSImage] = [:]
    private var cgImageCache: [CachedCGImage] = []
    private var cgImageCursor = 0
    private var reusableBitmap: ReusableBitmap?
    private var solidAttributes: (color: NSColor, attrs: [NSAttributedString.Key: Any])?

    /// Gradients, symbols, and cached CGImages hold dynamic colors resolved for one appearance.
    func invalidateResolvedColors() {
        gradients.removeAll()
        symbols.removeAll()
        cgImageCache.removeAll(keepingCapacity: true)
        cgImageCursor = 0
        reusableBitmap = nil
        solidAttributes = nil
    }

    func geometry(for plan: StatusPlan, comparing oldPlan: StatusPlan? = nil) -> StatusGeometry {
        let sample = StatusLabelParts(plan.widthSample)
        let count = max(sample.number.count, plan.parts.number.count, oldPlan?.parts.number.count ?? 0)
        var widths: [CGFloat] = []
        var origins: [CGFloat] = []
        widths.reserveCapacity(count)
        origins.reserveCapacity(count)
        var numberWidth: CGFloat = 0
        for index in 0..<count {
            let width = textWidth(String(StatusLabelParts.character(in: sample.number, columnCount: count, at: index) ?? "8"))
            origins.append(numberWidth)
            widths.append(width)
            numberWidth += width
        }
        let prefixWidth = textWidth(sample.prefix)
        let valueWidth = prefixWidth + numberWidth + textWidth(sample.suffix)
        let leadingWidth: CGFloat = (plan.samples != nil || plan.fallbackSeries != nil) ? 22 : (plan.glyph != nil ? 14 : 0)
        let gap: CGFloat = (leadingWidth > 0 && valueWidth > 0) ? 4 : 0
        return StatusGeometry(size: NSSize(width: max(12, leadingWidth + gap + valueWidth), height: Self.height),
                              leadingWidth: leadingWidth, valueOriginX: leadingWidth + gap,
                              samplePrefixWidth: prefixWidth, numberColumnWidths: widths, numberColumnOrigins: origins)
    }

    func image(for plan: StatusPlan) -> NSImage {
        let geometry = self.geometry(for: plan)
        return image(size: geometry.size) { drawBase(plan, geometry: geometry, includeNumber: true, in: $0) }
    }

    /// The layers that hold still during a digit roll: chart, glyph, prefix, suffix.
    func baseLayer(for plan: StatusPlan, geometry: StatusGeometry) -> CGImage? {
        bitmap(size: geometry.size) { drawBase(plan, geometry: geometry, includeNumber: false, in: $0) }
    }

    /// The plan's number in the shimmer's highlight color, clipped per column.
    func shimmerHighlight(for plan: StatusPlan, geometry: StatusGeometry) -> CGImage? {
        let number = plan.parts.number
        guard !number.isEmpty else { return nil }
        let highlight = plan.color.blended(withFraction: 0.72, of: .white) ?? .white
        return bitmap(size: geometry.size) { drawNumber(number, color: highlight, geometry: geometry, in: $0) }
    }

    /// Blits the cached base 1:1 (no resampling), then draws only the rolling digit columns.
    func rollFrame(base: CGImage, geometry: StatusGeometry, from oldNumber: String, to newNumber: String,
                   oldColor: NSColor, newColor: NSColor, progress: CGFloat, travel: CGFloat) -> NSImage {
        let fullRect = CGRect(origin: .zero, size: geometry.size)
        let exactCover = isPixelAligned(fullRect, cgImage: base)
        return image(size: geometry.size, clearFirst: !exactCover) { ctx in
            ctx.saveGState()
            ctx.interpolationQuality = .none
            ctx.setShouldAntialias(false)
            if exactCover { ctx.setBlendMode(.copy) }
            ctx.draw(base, in: fullRect)
            ctx.restoreGState()
            let count = geometry.numberColumnWidths.count
            for index in 0..<count {
                let oldChar = StatusLabelParts.character(in: oldNumber, columnCount: count, at: index)
                let newChar = StatusLabelParts.character(in: newNumber, columnCount: count, at: index)
                if oldChar == newChar {
                    if let newChar { drawCharacter(newChar, at: index, color: newColor, alpha: 1, geometry: geometry, in: ctx) }
                } else if oldChar?.isNumber ?? true, newChar?.isNumber ?? true {
                    if let oldChar {
                        drawCharacter(oldChar, at: index, color: oldColor, alpha: 1 - progress,
                                      yOffset: travel * progress, geometry: geometry, in: ctx)
                    }
                    if let newChar {
                        drawCharacter(newChar, at: index, color: newColor, alpha: progress,
                                      yOffset: -travel * (1 - progress), geometry: geometry, in: ctx)
                    }
                } else if let newChar {
                    drawCharacter(newChar, at: index, color: newColor, alpha: 1, geometry: geometry, in: ctx)
                }
            }
        }
    }

    /// Composites the two finished images via CoreGraphics; centers `oldImage` when widths differ.
    func crossfadeFrame(from oldImage: NSImage, to newImage: NSImage, progress: CGFloat) -> NSImage {
        let size = newImage.size
        if progress <= 0, oldImage.size == size { return oldImage }
        if progress >= 1 { return newImage }
        let oldRect = NSRect(x: (size.width - oldImage.size.width) / 2,
                             y: (size.height - oldImage.size.height) / 2,
                             width: oldImage.size.width, height: oldImage.size.height)
        let newRect = NSRect(origin: .zero, size: size)
        let (oldCG, newCG) = (cgImage(for: oldImage), cgImage(for: newImage))
        if let oldCG, let newCG, oldImage.size == size,
           isPixelAligned(oldRect, cgImage: oldCG), isPixelAligned(newRect, cgImage: newCG) {
            return image(size: size, appKitDrawing: false, clearFirst: false) { ctx in
                ctx.interpolationQuality = .none
                ctx.setShouldAntialias(false)
                ctx.setBlendMode(.copy)
                ctx.setAlpha(1 - progress)
                ctx.draw(oldCG, in: oldRect)
                ctx.setBlendMode(.normal)
                ctx.setAlpha(progress)
                ctx.draw(newCG, in: newRect)
            }
        }
        return image(size: size, appKitDrawing: false, clearFirst: true) { ctx in
            drawImage(oldImage, cached: oldCG, in: oldRect, alpha: 1 - progress, ctx: ctx)
            drawImage(newImage, cached: newCG, in: newRect, alpha: progress, ctx: ctx)
        }
    }

    /// A soft band of nine alpha slices sweeps left to right across the number.
    func shimmerFrame(base: NSImage, highlight: CGImage, geometry: StatusGeometry, progress: CGFloat) -> NSImage {
        let bandWidth = max(6, min(12, geometry.numberWidth * 0.55))
        let bandStart = geometry.numberOriginX - bandWidth + (geometry.numberWidth + bandWidth * 2) * progress
        let (minX, maxX) = (geometry.numberOriginX - 1, geometry.suffixOriginX + 1)
        if base.size == geometry.size, bandStart + bandWidth + 0.5 <= minX || bandStart >= maxX { return base }
        let fullRect = CGRect(origin: .zero, size: geometry.size)
        let baseCG = cgImage(for: base)
        let baseCovers = base.size == geometry.size && baseCG.map { isPixelAligned(fullRect, cgImage: $0) } == true
        let sliceWidth = bandWidth / CGFloat(Self.shimmerAlphas.count)
        let sliceW = sliceWidth + 0.5
        return image(size: geometry.size, appKitDrawing: false, clearFirst: !baseCovers) { ctx in
            ctx.interpolationQuality = .none
            ctx.setShouldAntialias(false)
            if baseCovers, let baseCG {
                ctx.setBlendMode(.copy)
                ctx.draw(baseCG, in: fullRect)
                ctx.setBlendMode(.normal)
            } else {
                drawImage(base, cached: baseCG, in: NSRect(origin: .zero, size: base.size), alpha: 1, ctx: ctx)
            }
            for (slice, alpha) in Self.shimmerAlphas.enumerated() {
                let sliceX = bandStart + CGFloat(slice) * sliceWidth
                guard sliceX + sliceW > minX, sliceX < maxX else { continue }
                ctx.saveGState()
                ctx.clip(to: CGRect(x: sliceX, y: 0, width: sliceW, height: geometry.height))
                ctx.setAlpha(alpha)
                ctx.draw(highlight, in: fullRect)
                ctx.restoreGState()
            }
        }
    }

    private func isPixelAligned(_ rect: CGRect, cgImage: CGImage) -> Bool {
        let (sx, sy) = (rect.origin.x * scale, rect.origin.y * scale)
        return sx == sx.rounded() && sy == sy.rounded()
            && rect.width * scale == CGFloat(cgImage.width) && rect.height * scale == CGFloat(cgImage.height)
    }

    private func cgImage(for image: NSImage) -> CGImage? {
        for entry in cgImageCache where entry.image === image { return entry.cgImage }
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        let entry = CachedCGImage(image: image, cgImage: cg)
        if cgImageCache.count < 4 {
            cgImageCache.append(entry)
        } else {
            cgImageCache[cgImageCursor] = entry
            cgImageCursor = (cgImageCursor + 1) & 3
        }
        return cg
    }

    private func drawImage(_ image: NSImage, cached cgImage: CGImage?, in rect: NSRect, alpha: CGFloat, ctx: CGContext) {
        guard alpha > 0 else { return }
        if let cgImage {
            let aligned = isPixelAligned(rect, cgImage: cgImage)
            ctx.saveGState()
            ctx.interpolationQuality = aligned ? .none : .high
            ctx.setShouldAntialias(!aligned)
            if alpha < 1 { ctx.setAlpha(alpha) }
            ctx.draw(cgImage, in: rect)
            ctx.restoreGState()
        } else {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: alpha)
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    private func bitmap(size: NSSize, appKitDrawing: Bool = true, clearFirst: Bool = true,
                        _ draw: (CGContext) -> Void) -> CGImage? {
        let width = max(1, Int((size.width * scale).rounded(.up)))
        let height = max(1, Int((size.height * scale).rounded(.up)))
        let entry: ReusableBitmap
        let isFresh: Bool
        if let cached = reusableBitmap, cached.width == width, cached.height == height, cached.scale == scale {
            (entry, isFresh) = (cached, false)
        } else {
            guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: Self.colorSpace, bitmapInfo: Self.bitmapInfo) else { return nil }
            ctx.scaleBy(x: scale, y: scale)
            entry = ReusableBitmap(width: width, height: height, scale: scale, ctx: ctx,
                                   nsContext: NSGraphicsContext(cgContext: ctx, flipped: false))
            reusableBitmap = entry
            isFresh = true
        }
        let ctx = entry.ctx
        ctx.saveGState()
        if !isFresh && (clearFirst || size.width * scale != CGFloat(width) || size.height * scale != CGFloat(height)) {
            ctx.clear(CGRect(x: 0, y: 0, width: CGFloat(width) / scale, height: CGFloat(height) / scale))
        }
        if appKitDrawing {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = entry.nsContext
            draw(ctx)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            draw(ctx)
        }
        ctx.restoreGState()
        return ctx.makeImage()
    }

    private func image(size: NSSize, appKitDrawing: Bool = true, clearFirst: Bool = true,
                       _ draw: (CGContext) -> Void) -> NSImage {
        bitmap(size: size, appKitDrawing: appKitDrawing, clearFirst: clearFirst, draw)
            .map { NSImage(cgImage: $0, size: size) } ?? NSImage(size: size)
    }

    private func textSize(_ text: String) -> NSSize {
        if let cached = textSizes[text] { return cached }
        let size = (text as NSString).size(withAttributes: Self.fontAttributes)
        if textSizes.count >= 256 { textSizes.removeAll(keepingCapacity: true) }
        textSizes[text] = size
        return size
    }

    private func textWidth(_ text: String) -> CGFloat { text.isEmpty ? 0 : ceil(textSize(text).width) }

    private func drawText(_ text: String, atX x: CGFloat, color: NSColor, alpha: CGFloat = 1, yOffset: CGFloat = 0) {
        guard !text.isEmpty, alpha > 0 else { return }
        let attrs: [NSAttributedString.Key: Any]
        if alpha >= 1 {
            if let cached = solidAttributes, cached.color === color {
                attrs = cached.attrs
            } else {
                attrs = [.font: Self.font, .foregroundColor: color]
                solidAttributes = (color, attrs)
            }
        } else {
            attrs = [.font: Self.font, .foregroundColor: color.withAlphaComponent(alpha)]
        }
        (text as NSString).draw(at: NSPoint(x: x, y: (Self.height - textSize(text).height) / 2 + yOffset),
                                withAttributes: attrs)
    }

    private func drawNumber(_ number: String, color: NSColor, geometry: StatusGeometry, in ctx: CGContext) {
        let count = geometry.numberColumnWidths.count
        for index in 0..<count {
            if let ch = StatusLabelParts.character(in: number, columnCount: count, at: index) {
                drawCharacter(ch, at: index, color: color, alpha: 1, geometry: geometry, in: ctx)
            }
        }
    }

    private func drawCharacter(_ character: Character, at index: Int, color: NSColor, alpha: CGFloat,
                               yOffset: CGFloat = 0, geometry: StatusGeometry, in ctx: CGContext) {
        guard index < geometry.numberColumnWidths.count, alpha > 0 else { return }
        let text = String(character)
        let x = geometry.numberOriginX + geometry.numberColumnOrigins[index]
            + max(0, (geometry.numberColumnWidths[index] - textWidth(text)) / 2)
        ctx.saveGState()
        ctx.clip(to: geometry.numberClipRect(at: index))
        drawText(text, atX: x, color: color, alpha: alpha, yOffset: yOffset)
        ctx.restoreGState()
    }

    private func drawBase(_ plan: StatusPlan, geometry: StatusGeometry, includeNumber: Bool, in ctx: CGContext) {
        let rect = CGRect(x: 0, y: 1, width: geometry.leadingWidth, height: geometry.height - 2)
        if let samples = plan.samples {
            drawTimelineSparkline(samples, plan: plan, in: rect, ctx: ctx)
        } else if let series = plan.fallbackSeries {
            let values = series.count >= 2 ? Array(series.suffix(60)) : (series.isEmpty ? [0, 0] : [series[0], series[0]])
            let normalize = Self.normalizer(values, domain: plan.domain, zeroBased: false)
            let points = values.enumerated().map { i, v in
                CGPoint(x: rect.minX + rect.width * CGFloat(i) / CGFloat(values.count - 1),
                        y: rect.minY + rect.height * normalize(v))
            }
            fillAndStroke([points], plan: plan, in: rect, ctx: ctx)
        } else if let glyph = plan.glyph, let symbol = tintedSymbol(glyph, color: plan.color) {
            let s = symbol.size
            symbol.draw(in: NSRect(x: 0, y: (geometry.height - s.height) / 2, width: s.width, height: s.height))
        }
        guard !plan.label.isEmpty else { return }
        let parts = plan.parts
        guard !parts.number.isEmpty else {
            if includeNumber {
                let valueWidth = max(0, geometry.size.width - geometry.valueOriginX)
                drawText(plan.label, atX: geometry.valueOriginX + max(0, valueWidth - textSize(plan.label).width),
                         color: plan.color)
            }
            return
        }
        if !parts.prefix.isEmpty { drawText(parts.prefix, atX: geometry.valueOriginX, color: plan.color) }
        if includeNumber { drawNumber(parts.number, color: plan.color, geometry: geometry, in: ctx) }
        if !parts.suffix.isEmpty { drawText(parts.suffix, atX: geometry.suffixOriginX, color: plan.color) }
    }

    /// Segments honor monitor-session boundaries so history never connects across a restart.
    private func drawTimelineSparkline(_ samples: [StatusRenderSignature.Sample], plan: StatusPlan,
                                       in rect: CGRect, ctx: CGContext) {
        let timeline = TimelineWindow(end: plan.timelineEnd, duration: plan.timelineDuration)
        let visible = timeline.visible(samples)
        guard !visible.isEmpty else { return }
        let normalize = Self.normalizer(visible.lazy.map(\.value), domain: plan.domain,
                                        zeroBased: plan.zeroBasedDynamicDomain)
        func point(_ s: StatusRenderSignature.Sample) -> CGPoint {
            CGPoint(x: rect.minX + rect.width * CGFloat(timeline.fraction(for: s.timestamp)),
                    y: rect.minY + rect.height * normalize(s.value))
        }
        let segments = TimelineChartRendering.segments(samples: visible, timeline: timeline,
                                                       gapThreshold: SystemMonitor.chartSampleGapThreshold,
                                                       maximumPointCount: plan.timelineMaximumCount)
        guard !segments.isEmpty else { return }
        fillAndStroke(segments.filter { $0.count >= 2 }.map { $0.map(point) }, plan: plan, in: rect, ctx: ctx)
        func dot(_ s: StatusRenderSignature.Sample) {
            let c = point(s)
            ctx.setFillColor((plan.sampleColor?(s.value) ?? plan.color).cgColor)
            ctx.fillEllipse(in: CGRect(x: c.x - 1.5, y: c.y - 1.5, width: 3, height: 3))
        }
        // Keep singleton session observations visible and mark multi-point endpoints.
        for (index, segment) in segments.enumerated() where segment.count == 1 {
            if index == segments.count - 1, !plan.showsLatestEndpoint { continue }
            dot(segment[0])
        }
        if plan.showsLatestEndpoint, let latest = segments.last, latest.count >= 2, let sample = latest.last {
            dot(sample)
        }
    }

    private static func normalizer<Values: Sequence>(
        _ values: Values, domain: ClosedRange<Double>?, zeroBased: Bool
    ) -> (Double) -> CGFloat where Values.Element == Double {
        let (low, span): (Double, Double)
        if let domain {
            (low, span) = (domain.lowerBound, max(domain.upperBound - domain.lowerBound, 0.0001))
        } else {
            var lowest: Double?
            var highest: Double?
            for value in values {
                lowest = lowest.map { min($0, value) } ?? value
                highest = highest.map { max($0, value) } ?? value
            }
            if zeroBased {
                (low, span) = (0, max(highest ?? 0, 1))
            } else {
                let (minVal, maxVal) = (lowest ?? 0, highest ?? 1)
                let pad = max((maxVal - minVal) * 0.18, 0.0001)
                (low, span) = (minVal - pad, max((maxVal + pad) - (minVal - pad), 0.0001))
            }
        }
        return { CGFloat(min(max(($0 - low) / span, 0), 1)) }
    }

    private func fillAndStroke(_ segments: [[CGPoint]], plan: StatusPlan, in rect: CGRect, ctx: CGContext) {
        let (line, area) = (CGMutablePath(), CGMutablePath())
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
        let lineSpec = plan.gradient ?? Self.twoStop(plan.color, plan.color)
        let areaSpec = plan.areaGradient ?? plan.gradient?.opacity(0.22)
            ?? Self.twoStop(plan.color.withAlphaComponent(0.32), plan.color.withAlphaComponent(0.03))
        for (spec, path, stroked) in [(areaSpec, area, false), (lineSpec, line, true)] {
            guard let gradient = cgGradient(spec) else { continue }
            ctx.saveGState()
            ctx.addPath(path)
            if stroked {
                ctx.setLineWidth(1.5)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.replacePathWithStrokedPath()
            }
            ctx.clip()
            ctx.drawLinearGradient(gradient, start: CGPoint(x: rect.midX, y: rect.maxY),
                                   end: CGPoint(x: rect.midX, y: rect.minY), options: Self.gradientOptions)
            ctx.restoreGState()
        }
    }

    private static func twoStop(_ top: NSColor, _ bottom: NSColor) -> MetricGradientSpec {
        MetricGradientSpec(stops: [.init(color: Color(nsColor: top), location: 0),
                                   .init(color: Color(nsColor: bottom), location: 1)])
    }

    private func cgGradient(_ spec: MetricGradientSpec) -> CGGradient? {
        let key = GradientKey(colors: spec.stops.map(\.color), locations: spec.stops.map(\.location))
        if let cached = gradients[key] { return cached }
        let resolved = spec.stops.compactMap { stop in
            NSColor(stop.color).usingColorSpace(.sRGB).map { ($0.cgColor, stop.location) }
        }
        guard let first = resolved.first else { return nil }
        let colors = resolved.count == 1 ? [first.0, first.0] : resolved.map(\.0)
        let locations = resolved.count == 1 ? [CGFloat(0), CGFloat(1)] : resolved.map(\.1)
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
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        let image = base.withSymbolConfiguration(config) ?? base
        image.isTemplate = false
        if symbols.count >= 16 { symbols.removeAll() }
        symbols[key] = image
        return image
    }
}
