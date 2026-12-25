import CoreGraphics
import Foundation

/// Turns a filled glyph into the lines a pen would draw. Font outlines trace both
/// edges of every stem, which reads as hollow lettering and doubles pointer travel.
enum GlyphCenterline {
    private static let pixelsPerPoint: CGFloat = 2
    private static let margin = 2
    private static let maxSide = 512

    private struct Pixel: Hashable {
        var x: Int
        var y: Int
    }

    private static let ring = [
        Pixel(x: 0, y: -1), Pixel(x: 1, y: -1), Pixel(x: 1, y: 0), Pixel(x: 1, y: 1),
        Pixel(x: 0, y: 1), Pixel(x: -1, y: 1), Pixel(x: -1, y: 0), Pixel(x: -1, y: -1),
    ]

    /// Strokes relative to the glyph origin in points, with Y pointing down.
    static func strokes(_ path: CGPath) -> [[CGPoint]] {
        let box = path.boundingBoxOfPath
        guard !box.isNull, box.width.isFinite, box.height.isFinite else { return [] }
        let scale = min(pixelsPerPoint, CGFloat(maxSide - 2 * margin) / max(box.width, box.height, 1))
        let width = Int(ceil(box.width * scale)) + 2 * margin
        let height = Int(ceil(box.height * scale)) + 2 * margin
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ), let bytes = context.data?.assumingMemoryBound(to: UInt8.self) else { return [] }
        context.setFillColor(gray: 1, alpha: 1)
        context.translateBy(x: CGFloat(margin), y: CGFloat(margin))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.addPath(path)
        context.fillPath()
        var ink = (0..<width * height).map { bytes[$0] > 127 }
        thin(&ink, width: width, height: height)
        return trace(ink, width: width, height: height).map { pixels in
            let line = simplify(smooth(pixels.map { CGPoint(x: $0.x, y: $0.y) }), tolerance: 0.2)
            return line.map {
                CGPoint(x: box.minX + ($0.x + 0.5 - CGFloat(margin)) / scale,
                        y: ($0.y + 0.5 - CGFloat(height - margin)) / scale - box.minY)
            }
        }
    }

    /// Zhang-Suen thinning. The margin keeps every neighbor lookup in bounds.
    private static func thin(_ ink: inout [Bool], width: Int, height: Int) {
        let offsets = ring.map { $0.y * width + $0.x }
        var changed = true
        while changed {
            changed = false
            for pass in 0..<2 {
                var removed: [Int] = []
                for y in 1..<height - 1 {
                    for x in 1..<width - 1 where ink[y * width + x] {
                        let index = y * width + x
                        let near = offsets.map { ink[index + $0] }
                        let count = near.lazy.filter { $0 }.count
                        guard (2...6).contains(count),
                              (0..<8).filter({ !near[$0] && near[($0 + 1) % 8] }).count == 1 else { continue }
                        let keep = pass == 0
                            ? (near[0] && near[2] && near[4]) || (near[2] && near[4] && near[6])
                            : (near[0] && near[2] && near[6]) || (near[0] && near[4] && near[6])
                        if !keep { removed.append(index) }
                    }
                }
                for index in removed { ink[index] = false }
                if !removed.isEmpty { changed = true }
            }
        }
    }

    /// Walks the thinned lines, keeping direction through junctions as a pen does.
    private static func trace(_ ink: [Bool], width: Int, height: Int) -> [[Pixel]] {
        var remaining: Set<Pixel> = []
        for y in 0..<height { for x in 0..<width where ink[y * width + x] { remaining.insert(Pixel(x: x, y: y)) } }
        var drawn: Set<Pixel> = []
        func neighbors(_ pixel: Pixel, in set: Set<Pixel>) -> [Pixel] {
            ring.map { Pixel(x: pixel.x + $0.x, y: pixel.y + $0.y) }.filter(set.contains)
        }
        func earlier(_ a: Pixel, _ b: Pixel) -> Bool {
            (a.x + a.y, a.x, a.y) < (b.x + b.y, b.x, b.y)
        }
        var walks: [[Pixel]] = []
        while !remaining.isEmpty {
            // Start at a line end when there is one, otherwise anywhere on a loop.
            let ends = remaining.filter { neighbors($0, in: remaining).count <= 1 }
            guard var current = (ends.isEmpty ? remaining : ends).min(by: earlier) else { break }
            let joint = neighbors(current, in: drawn).min(by: earlier)
            var walk = [current]
            remaining.remove(current)
            while true {
                let back = walk[max(0, walk.count - 6)]
                let heading = (x: Double(current.x - back.x), y: Double(current.y - back.y))
                func score(_ next: Pixel) -> Double {
                    let step = (x: Double(next.x - current.x), y: Double(next.y - current.y))
                    let length = hypot(step.x, step.y)
                    // Prefer the straightest path, then the direct neighbor over the diagonal.
                    return (heading.x * step.x + heading.y * step.y) / (length * max(1, hypot(heading.x, heading.y)))
                        - length * 0.05
                }
                guard let next = neighbors(current, in: remaining).max(by: {
                    let (a, b) = (score($0), score($1))
                    return a == b ? earlier($1, $0) : a < b
                }) else { break }
                walk.append(next)
                remaining.remove(next)
                current = next
            }
            drawn.formUnion(walk)
            // Thinning leaves tiny spurs beside finished lines. Keep free-standing dots.
            if joint != nil, walk.count < 5 { continue }
            let recent = Set(walk.suffix(4))
            if let close = neighbors(current, in: drawn).filter({ !recent.contains($0) }).min(by: earlier) {
                walk.append(close)
            }
            if let joint { walk.insert(joint, at: 0) }
            if walk.count == 1 { walk.append(Pixel(x: walk[0].x + 3, y: walk[0].y)) }
            walks.append(walk)
        }
        return walks
    }

    private static func smooth(_ points: [CGPoint]) -> [CGPoint] {
        guard points.count > 4 else { return points }
        var line = points
        for _ in 0..<3 {
            let source = line
            for index in 1..<source.count - 1 {
                line[index] = CGPoint(x: (source[index - 1].x + 2 * source[index].x + source[index + 1].x) / 4,
                                      y: (source[index - 1].y + 2 * source[index].y + source[index + 1].y) / 4)
            }
        }
        return line
    }

    /// Douglas-Peucker without recursion. A closed loop splits at its farthest point first.
    private static func simplify(_ points: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var keep = Set([0, points.count - 1])
        var spans = [(0, points.count - 1)]
        while let (start, end) = spans.popLast() {
            guard end - start > 1 else { continue }
            let a = points[start], b = points[end]
            let dx = b.x - a.x, dy = b.y - a.y
            let length = hypot(dx, dy)
            var far = (index: start, distance: CGFloat(0))
            for index in start + 1..<end {
                let p = points[index]
                let distance = length < 0.001 ? hypot(p.x - a.x, p.y - a.y)
                    : abs(dx * (p.y - a.y) - dy * (p.x - a.x)) / length
                if distance > far.distance { far = (index, distance) }
            }
            guard far.distance > tolerance else { continue }
            keep.insert(far.index)
            spans += [(start, far.index), (far.index, end)]
        }
        return keep.sorted().map { points[$0] }
    }
}
