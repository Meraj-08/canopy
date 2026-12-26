import CoreGraphics
import Foundation

/// Time-based reveal for streamed ink. It holds no task, so clearing the
/// annotation on Stop or takeover ends the drawing on the next frame.
enum InkReveal {
    static let pointsPerSecond = 900.0
    static let maxDuration = 1.2

    static func length(_ strokes: [[CGPoint]]) -> Double {
        strokes.reduce(0) { total, stroke in
            total + zip(stroke, stroke.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
        }
    }

    static func duration(_ strokes: [[CGPoint]]) -> Double {
        min(maxDuration, length(strokes) / pointsPerSecond)
    }

    /// The ink drawn after `elapsed` seconds, ending part way along a segment.
    static func visible(_ strokes: [[CGPoint]], elapsed: Double) -> [[CGPoint]] {
        let duration = duration(strokes)
        guard elapsed < duration else { return strokes }
        guard elapsed > 0 else { return [] }
        var remaining = length(strokes) * elapsed / duration
        var result: [[CGPoint]] = []
        for stroke in strokes {
            guard let first = stroke.first else { continue }
            var drawn = [first]
            for (from, to) in zip(stroke, stroke.dropFirst()) {
                let segment = hypot(to.x - from.x, to.y - from.y)
                guard segment <= remaining else {
                    let t = remaining / segment
                    drawn.append(CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
                    return result + [drawn]
                }
                remaining -= segment
                drawn.append(to)
            }
            result.append(drawn)
        }
        return result
    }
}
