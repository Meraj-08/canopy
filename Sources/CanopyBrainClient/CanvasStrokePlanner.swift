import CoreGraphics
import CoreText
import Foundation

/// Produces ordered pen-down polylines in the caller's top-left point space.
public enum CanvasStrokePlanner {
    public static let maxTextBytes = 2048
    public static let maxStrokes = 512
    public static let maxPoints = 8192

    public static func handwriting(_ text: String, in bounds: CGRect) throws -> [[CGPoint]] {
        guard valid(bounds), text.utf8.count <= maxTextBytes else {
            throw NativeInputError.invalidBounds("Drawing text or bounds exceed canvas limits.")
        }
        let font = CTFontCreateWithName("Noteworthy-Light" as CFString, 48, nil)
        let attributes = [NSAttributedString.Key(kCTFontAttributeName as String): font]
        let attributed = NSAttributedString(string: text, attributes: attributes)
        let setter = CTTypesetterCreateWithAttributedString(attributed)
        // Wrap before fitting, leaving enough room for descenders and multiple scripts.
        let lineWidth = max(96, (bounds.width / bounds.height) * 192)
        var contours: [[CGPoint]] = []
        var traced: [CTFont: [CGGlyph: [[CGPoint]]]] = [:]
        var offset = 0
        var baseline: CGFloat = 0
        while offset < attributed.length {
            let count = CTTypesetterSuggestLineBreak(setter, offset, lineWidth)
            guard count > 0 else { break }
            let line = CTTypesetterCreateLine(setter, CFRange(location: offset, length: count))
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                let runFont = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
                let count = CTRunGetGlyphCount(run)
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var positions = [CGPoint](repeating: .zero, count: count)
                CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &glyphs)
                CTRunGetPositions(run, CFRange(location: 0, length: 0), &positions)
                for (glyph, position) in zip(glyphs, positions) {
                    let origin = CGPoint(x: position.x, y: baseline - position.y)
                    let strokes: [[CGPoint]]
                    if let known = traced[runFont]?[glyph] {
                        strokes = known
                    } else {
                        if let path = CTFontCreatePathForGlyph(runFont, glyph, nil), !path.isEmpty {
                            strokes = GlyphCenterline.strokes(path)
                        } else {
                            // Color glyphs can have ink but no vector outline.
                            strokes = bitmapStrokes(font: runFont, glyph: glyph, origin: .zero)
                        }
                        traced[runFont, default: [:]][glyph] = strokes
                    }
                    contours.append(contentsOf: strokes.map { stroke in
                        stroke.map { CGPoint(x: origin.x + $0.x, y: origin.y + $0.y) }
                    })
                }
            }
            guard contours.count <= maxStrokes else { throw complexityError }
            offset += count
            baseline += 64
        }
        let extent = boundingBox(contours.joined())
        guard !extent.isNull, extent.width > 0, extent.height > 0 else {
            throw NativeInputError.invalidBounds("Text has no drawable ink.")
        }
        let scale = min(bounds.width / extent.width, bounds.height / extent.height)
        let strokes = contours.map { contour in
            penMark(contour.map {
                CGPoint(x: bounds.minX + ($0.x - extent.minX) * scale,
                        y: bounds.minY + ($0.y - extent.minY) * scale)
            }, in: bounds)
        }
        guard strokes.reduce(0, { $0 + $1.count }) <= maxPoints else { throw complexityError }
        return strokes
    }

    public static func freehand(points: [CGPoint], in bounds: CGRect) throws -> [[CGPoint]] {
        guard valid(bounds), (2...CanvasRequest.maxDrawPoints).contains(points.count),
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite && bounds.contains($0) }) else {
            throw NativeInputError.invalidBounds("Freehand stroke must stay inside the drawing bounds.")
        }
        return [points]
    }

    static func streamingWaypoints(_ stroke: [CGPoint]) -> [CGPoint] {
        guard let start = stroke.first else { return [] }
        var waypoints = [start]
        for (from, to) in zip(stroke, stroke.dropFirst()) {
            let count = max(1, Int(min(16, ceil(distance(from, to) / 12))))
            for step in 1...count {
                waypoints.append(step == count ? to : lerp(from, to, CGFloat(step) / CGFloat(count)))
            }
        }
        return waypoints
    }

    private static var complexityError: NativeInputError {
        .invalidBounds("Drawing is too complex for one operation.")
    }

    private static func valid(_ bounds: CGRect) -> Bool {
        !bounds.isNull && !bounds.isInfinite && bounds.width > 0 && bounds.height > 0
            && bounds.minX.isFinite && bounds.minY.isFinite && bounds.maxX.isFinite && bounds.maxY.isFinite
    }

    private static func boundingBox(_ points: some Sequence<CGPoint>) -> CGRect {
        points.reduce(.null) { $0.union(CGRect(origin: $1, size: .zero)) }
    }

    /// Dots shrink with the text. Keep each one long enough for a canvas to register.
    private static func penMark(_ stroke: [CGPoint], in bounds: CGRect) -> [CGPoint] {
        let length = zip(stroke, stroke.dropFirst()).reduce(0) { $0 + distance($1.0, $1.1) }
        guard length < 2.2, bounds.width >= 2.4, let first = stroke.first else { return stroke }
        let x = min(max(first.x - 1.2, bounds.minX), bounds.maxX - 2.4)
        return [CGPoint(x: x, y: first.y), CGPoint(x: x + 2.4, y: first.y)]
    }

    private static func bitmapStrokes(font: CTFont, glyph: CGGlyph, origin: CGPoint) -> [[CGPoint]] {
        var glyph = glyph
        let bounds = CTFontGetBoundingRectsForGlyphs(font, .default, &glyph, nil, 1)
        let size = 32
        guard valid(bounds), let context = CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ), let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        context.scaleBy(x: CGFloat(size) / bounds.width, y: CGFloat(size) / bounds.height)
        var position = CGPoint(x: -bounds.minX, y: -bounds.minY)
        CTFontDrawGlyphs(font, &glyph, &position, 1, context)
        var strokes: [[CGPoint]] = []
        for row in stride(from: 1, to: size, by: 3) {
            var start: Int?
            for column in 0...size {
                if column < size && pixels[(row * size + column) * 4 + 3] > 127 {
                    if start == nil { start = column }
                } else if let first = start {
                    let y = origin.y - bounds.maxY + (CGFloat(row) + 0.5) * bounds.height / CGFloat(size)
                    strokes.append([first, column].map {
                        CGPoint(x: origin.x + bounds.minX + CGFloat($0) * bounds.width / CGFloat(size), y: y)
                    })
                    start = nil
                }
            }
        }
        return strokes
    }

    private static func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(b.x - a.x, b.y - a.y)
    }

    private static func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }
}
