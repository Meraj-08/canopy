import CoreGraphics
import CryptoKit
import Foundation

/// Only the canvas participates. A note edit outside this rectangle is immaterial.
/// The full snapshot and the restored pixels never leave the comparison.
struct InkBaseline: Sendable {
    let window, canvas: CGRect
    let width, height: Int
    let points: [CGPoint]
    private let digest: SHA256.Digest

    private static func crop(_ frame: CanvasPixels, window: CGRect, canvas: CGRect) -> (Data, CGRect)? {
        let w = frame.width, h = frame.height
        guard (1...8192).contains(w), (1...8192).contains(h), w * h <= 16_777_216,
              frame.bytes.count == w * h * 4, !window.isEmpty, window.contains(canvas), !canvas.isEmpty,
              window.width.isFinite, window.height.isFinite else { return nil }
        let sx = CGFloat(w) / window.width, sy = CGFloat(h) / window.height
        let box = CGRect(x: (canvas.minX - window.minX) * sx, y: (canvas.minY - window.minY) * sy,
                         width: canvas.width * sx, height: canvas.height * sy).integral
        guard CGRect(x: 0, y: 0, width: w, height: h).contains(box) else { return nil }
        var bytes = Data()
        bytes.reserveCapacity(Int(box.width * box.height) * 4)
        for row in Int(box.minY)..<Int(box.maxY) {
            let start = (row * w + Int(box.minX)) * 4
            bytes.append(frame.bytes[start..<(start + Int(box.width) * 4)])
        }
        return (bytes, box)
    }

    // Support a thin, unambiguous pen on clear paper. Reject crossings, loops,
    // tiny segments and a tail that could paint back over the interrupted line.
    private static func raster(_ points: [CGPoint], frame: CanvasPixels, window: CGRect,
                               box: CGRect) -> [[Int]]? {
        let w = Int(box.width)
        func pixel(_ p: CGPoint) -> CGPoint {
            CGPoint(x: (p.x - window.minX) * CGFloat(frame.width) / window.width - box.minX,
                    y: (p.y - window.minY) * CGFloat(frame.height) / window.height - box.minY)
        }
        var lines: [[Int]] = []
        var seen = [Int: Int]()
        for (a, b) in zip(points, points.dropFirst()) {
            let u = pixel(a), v = pixel(b)
            let dx = v.x - u.x, dy = v.y - u.y
            let count = Int(max(abs(v.x.rounded() - u.x.rounded()), abs(v.y.rounded() - u.y.rounded())))
            guard count >= 2, seen.count + count < 16384 else { return nil }
            var line = [Int]()
            for step in (lines.isEmpty ? 0 : 1)...count {
                let t = CGFloat(step) / CGFloat(count)
                let x = Int((u.x + dx * t).rounded()), y = Int((u.y + dy * t).rounded())
                if let previous = line.last ?? lines.last?.last {
                    guard abs(x - previous % w) <= 1, abs(y - previous / w) <= 1 else { return nil }
                }
                guard x >= 2, x < w - 2, y >= 2, y < Int(box.height) - 2 else { return nil }
                let i = y * w + x
                guard seen[i] == nil else { return nil }
                for d in [-w, 0, w] {
                    for j in (i+d-1)...(i+d+1) {
                        if let prior = seen[j], seen.count - prior > 2 { return nil }
                    }
                }
                seen[i] = seen.count
                line.append(i)
            }
            lines.append(line)
        }
        return lines
    }

    init?(_ frame: CanvasPixels, window: CGRect, canvas: CGRect, points: [CGPoint]) {
        guard (3...CanvasRequest.maxDrawPoints).contains(points.count), points.allSatisfy({ canvas.contains($0) }),
              let (bytes, box) = Self.crop(frame, window: window, canvas: canvas),
              let lines = Self.raster(points, frame: frame, window: window, box: box),
              let start = lines.first?.first else { return nil }
        let paper = bytes.subdata(in: start*4..<start*4+4)
        let w = Int(box.width)
        for line in lines {
            for i in line {
                for row in [i-w, i, i+w] {
                    for j in (row-1)...(row+1) {
                        guard bytes[j*4..<j*4+4] == paper else { return nil }
                    }
                }
            }
        }
        self.window = window
        self.canvas = canvas
        self.points = points
        self.width = frame.width
        self.height = frame.height
        self.digest = SHA256.hash(data: bytes)
    }

    func matches(_ frame: CanvasPixels, through index: Int, completedFrom before: CanvasPixels? = nil) -> Bool {
        guard index > 0, index < points.count, (index == points.count - 1) == (before != nil), frame.width == width, frame.height == height,
              let (bytes, box) = Self.crop(frame, window: window, canvas: canvas),
              let lines = Self.raster(points, frame: frame, window: window, box: box) else { return false }
        let prefix = lines.prefix(index).flatMap { $0 }
        guard prefix.count >= 17, let first = prefix.first,
              let low = prefix.map({ $0 % Int(box.width) }).min(),
              let high = prefix.map({ $0 % Int(box.width) }).max(), high - low > 2 else { return false }
        // Sample clear paper beside the line from this fresh frame only. The
        // original uniform corridor and digest authenticate that sample too.
        let w = Int(box.width)
        let occupied = Set(prefix)
        guard let neighbor = [first-1, first+1, first-w, first+w].first(where: { !occupied.contains($0) })
        else { return false }
        let paper = bytes.subdata(in: neighbor*4..<neighbor*4+4)
        let ink = bytes.subdata(in: first*4..<first*4+4)
        if let before {
            guard before.width == width, before.height == height,
                  let (prior, _) = Self.crop(before, window: window, canvas: canvas),
                  prior[first*4..<first*4+4] == ink else { return false }
        }
        guard (0..<3).contains(where: { abs(Int(ink[$0]) - Int(paper[$0])) >= 16 }) else { return false }
        var restored = bytes
        for i in prefix {
            let range = i*4..<i*4+4
            guard bytes[range] == ink else { return false }
            restored.replaceSubrange(range, with: paper)
        }
        return SHA256.hash(data: restored) == digest
    }
}

/// AX objects stay local to the main actor. No authority, executor or capture closure is retained.
struct InkSurface: Equatable {
    let window, canvas, pen, zoom: AnyHashable
    let scale: Double
    let transform: CGAffineTransform
    let scroll: [Double]
    let bounds: CGRect
    let target: InputTargetIdentity
    let displays: [WindowDisplay]

    func matches(_ other: Self) -> Bool {
        window == other.window && canvas == other.canvas && pen == other.pen && zoom == other.zoom &&
            transform == other.transform &&
            [transform.a, transform.b, transform.c, transform.d, transform.tx, transform.ty].allSatisfy(\.isFinite) &&
            transform.a * transform.d != transform.b * transform.c &&
            scale.isFinite && scale > 0 && scale == other.scale && scroll == other.scroll &&
            scroll.allSatisfy(\.isFinite) && bounds == other.bounds && displays == other.displays &&
            target.bundleID == other.target.bundleID && target.pid == other.target.pid &&
            target.windowID == other.target.windowID && target.windowBounds == other.target.windowBounds &&
            target.displayID == other.target.displayID && target.documentPath?.isEmpty == false &&
            target.documentPath == other.target.documentPath && target.browserProfileID == other.target.browserProfileID
    }
}

@MainActor
package final class PartialInkEvidence {
    package let commandID: String
    package var tail: [CGPoint] { Array(baseline.points[index...]) }
    let surface: InkSurface
    let baseline: InkBaseline
    let index: Int
    package let expires: ContinuousClock.Instant
    private var consumed = false

    init(commandID: String, surface: InkSurface, baseline: InkBaseline, index: Int, expires: ContinuousClock.Instant) {
        self.commandID = commandID
        self.surface = surface
        self.baseline = baseline
        self.index = index
        self.expires = expires
    }

    private var invalidated = false
    package func invalidate() { invalidated = true }
    var valid: Bool { !invalidated && .now < expires }

    func verify(points: [CGPoint], current: () -> InkSurface?, capture: () async -> CanvasPixels?) async -> Bool {
        guard !consumed else { return false }
        consumed = true
        func valid() -> Bool {
            guard !Task.isCancelled, self.valid, let live = current() else { return false }
            return surface.matches(live)
        }
        guard points == tail, valid(), let frame = await capture(), valid() else { return false }
        let verified = await Task.detached { [baseline, index] in
            baseline.matches(frame, through: index)
        }.value
        return verified && valid()
    }
}
