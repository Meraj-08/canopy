import Foundation
@preconcurrency import ScreenCaptureKit

/// Local RGBX only. Never enter the observation pipeline or encode the still.
struct CanvasPixels: Sendable {
    let width, height: Int
    let bytes: Data

    static func capture(_ scope: WindowCaptureScope, current: @MainActor () -> Bool) async -> CanvasPixels? {
        guard scope.windowID != 0, await current(),
              let window = try? await LiveScreenCapturer.resolve(scope: scope, privacy: CapturePrivacyFilter()),
              window.windowID == scope.windowID, window.frame == scope.bounds,
              await current(), !Task.isCancelled else { return nil }
        let config = LiveScreenCapturer.configuration(scope: scope, maxDimension: 8192)
        let w = config.width, h = config.height
        guard w * h <= 16_777_216,
              let image = try? await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: config),
              image.width == w, image.height == h, await current(), !Task.isCancelled else { return nil }
        var bytes = Data(count: w * h * 4)
        let ok = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return ok ? CanvasPixels(width: w, height: h, bytes: bytes) : nil
    }

    static func cached(_ frame: CapturedObservationFrame) -> CanvasPixels? {
        guard let data = GesturePreview.pixels(frame) else { return nil }
        return CanvasPixels(width: Int(frame.imageSizePx.width), height: Int(frame.imageSizePx.height), bytes: data)
    }
}

struct CanvasVerification: Sendable {
    let window, canvas: CGRect
    let operation: CanvasOperation
    let paths: [[CGPoint]]

    struct Result: Sendable {
        let verified: Bool
        var percent = 0
    }

    var shortened: Bool {
        guard let plan = operation.drawingStrokes else { return false }
        func segments(_ strokes: [[CGPoint]]) -> Int {
            strokes.reduce(0) { $0 + max(0, $1.count - 1) }
        }
        return segments(paths) < segments(plan)
    }

    func compare(_ before: CanvasPixels, _ after: CanvasPixels) -> Result? {
        let w = before.width, h = before.height
        guard w == after.width, h == after.height, w > 0, h > 0,
              before.bytes.count == w * h * 4, after.bytes.count == before.bytes.count,
              !window.isEmpty, window.contains(canvas) else { return nil }
        let sx = CGFloat(w) / window.width, sy = CGFloat(h) / window.height
        func pixel(_ p: CGPoint) -> CGPoint {
            CGPoint(x: (p.x - window.minX) * sx, y: (p.y - window.minY) * sy)
        }
        let area = CGRect(origin: pixel(canvas.origin), size: CGSize(width: canvas.width * sx, height: canvas.height * sy))
        func index(_ p: CGPoint) -> Int? {
            guard area.contains(p), p.x >= 0, p.y >= 0, p.x < CGFloat(w), p.y < CGFloat(h) else { return nil }
            return (Int(p.y) * w + Int(p.x)) * 4
        }
        func contrast(_ lhs: CanvasPixels, _ i: Int, _ rhs: CanvasPixels, _ j: Int) -> Bool {
            for c in 0..<3 where abs(Int(lhs.bytes[i + c]) - Int(rhs.bytes[j + c])) >= 2 { return true }
            return false
        }
        func differs(_ i: Int, _ j: Int) -> Bool { contrast(before, i, after, j) }
        func changed(_ p: CGPoint) -> Bool {
            guard let i = index(p) else { return false }
            return differs(i, i)
        }
        func near(_ p: CGPoint) -> Bool {
            changed(p) || changed(CGPoint(x: p.x - 1, y: p.y)) || changed(CGPoint(x: p.x + 1, y: p.y)) ||
                changed(CGPoint(x: p.x, y: p.y - 1)) || changed(CGPoint(x: p.x, y: p.y + 1))
        }
        let flank = max(4, sx * 4)
        func newInk(_ i: Int, _ l: Int, _ r: Int) -> Bool {
            differs(i, i) && !contrast(before, i, before, l) && !contrast(before, i, before, r) &&
                contrast(after, i, after, l) && contrast(after, i, after, r)
        }
        // A round cap can already cover the endpoint. Follow only contiguous
        // ink, up to the same width limit used by the coverage flanks.
        func endpoint<C: Collection>(_ path: C) -> Bool where C.Element == CGPoint {
            guard let p = path.first else { return false }
            if near(p) { return true }
            guard let tip = index(p) else { return false }
            // Look one flank beyond the maximum overlap. The covered stroke,
            // not an outline surrounding the endpoint, establishes the background.
            var samples: [(i: Int, distance: CGFloat, left: Int, right: Int)] = []
            var distance: CGFloat = 0
            for (a, b) in zip(path, path.dropFirst()) {
                let dx = b.x - a.x, dy = b.y - a.y, length = hypot(dx, dy)
                guard length > 0 else { continue }
                let span = min(2 * flank - distance, length)
                let steps = Int(ceil(span * 2))
                let ox = flank * dy / length, oy = flank * dx / length
                for step in 1...steps {
                    let offset = span * CGFloat(step) / CGFloat(steps)
                    let x = a.x + dx * (offset / length), y = a.y + dy * (offset / length)
                    guard let i = index(CGPoint(x: x, y: y)),
                          let left = index(CGPoint(x: x - ox, y: y + oy)),
                          let right = index(CGPoint(x: x + ox, y: y - oy)),
                          !differs(left, left), !differs(right, right) else { return false }
                    samples.append((i, distance + offset, left, right))
                }
                distance += span
                if distance >= 2 * flank { break }
            }
            guard let stroke = samples.last, stroke.distance > flank else { return false }
            let l = stroke.left, r = stroke.right
            guard !contrast(before, l, before, r), newInk(stroke.i, l, r) else { return false }

            func ink(_ i: Int) -> Bool {
                contrast(before, i, before, l) && contrast(before, i, before, r) &&
                    contrast(after, i, after, l) && contrast(after, i, after, r)
            }
            guard ink(tip) else { return false }
            // Once drawing starts every sample must have been background.
            // Recolouring an old edge cannot establish the first new pixel.
            var joined = false
            for (position, sample) in samples.enumerated() {
                // A corner may obscure one side. If both sides are occupied,
                // only a continuous crossing of the original ink explains it.
                let background = !contrast(before, sample.left, before, l) ||
                    !contrast(before, sample.right, before, l)
                // Truncating a half-pixel probe can hit the empty corner between
                // diagonally touching pixels of a rounded, one-pixel raster.
                // Require the next probe to be new ink and check it normally.
                if background, !differs(sample.i, sample.i),
                   !contrast(before, sample.i, before, l), !contrast(before, sample.i, before, r),
                   position + 1 < samples.count {
                    let previous = position == 0 ? tip : samples[position - 1].i
                    let next = samples[position + 1].i
                    let incoming = abs(sample.i - previous) / 4, outgoing = abs(next - sample.i) / 4
                    if min(incoming, outgoing) == 1, max(incoming, outgoing) == w,
                       newInk(next, l, r) { continue }
                }
                if newInk(sample.i, l, r) {
                    guard background else { return false }
                    if !joined && sample.distance > flank { return false }
                    joined = true
                } else {
                    guard !joined, ink(sample.i) else { return false }
                    if !background {
                        guard !contrast(before, sample.i, before, tip),
                              !contrast(before, sample.left, before, tip),
                              !contrast(before, sample.right, before, tip) else { return false }
                    }
                }
            }
            return joined
        }
        // Probe the centerline at native resolution. A broad repaint across both
        // flanks is ambiguous. Bound work even on a path that retraces the screen.
        func coverage(_ path: [CGPoint], edge: Bool = false) -> (seen: CGFloat, length: CGFloat) {
            var seen: CGFloat = 0, length: CGFloat = 0
            for (a, b) in zip(path, path.dropFirst()) {
                let dx = b.x - a.x, dy = b.y - a.y, distance = hypot(dx, dy)
                guard distance > 0 else { continue }
                let count = min(512, Int(ceil(distance)))
                length += distance
                for i in 0..<count {
                    let t = (CGFloat(i) + 0.5) / CGFloat(count)
                    let x = a.x + t * dx, y = a.y + t * dy
                    func offset(_ distanceFromLine: CGFloat) -> CGPoint {
                        CGPoint(x: x - distanceFromLine * dy / distance, y: y + distanceFromLine * dx / distance)
                    }
                    let left = offset(-flank), right = offset(flank)
                    if edge {
                        guard near(offset(0)), changed(left) != changed(right) else { continue }
                    } else {
                        // New ink creates a contrast against stable neighbors.
                        // Removing or recoloring an existing line is ambiguous.
                        guard let l = index(left), let r = index(right), !differs(l, l), !differs(r, r) else { continue }
                        func covered(_ p: CGPoint) -> Bool {
                            guard let i = index(p) else { return false }
                            return newInk(i, l, r)
                        }
                        guard covered(offset(0)) || covered(offset(-1)) || covered(offset(1)) ||
                            covered(CGPoint(x: x - 1, y: y)) || covered(CGPoint(x: x + 1, y: y)) ||
                            covered(CGPoint(x: x, y: y - 1)) || covered(CGPoint(x: x, y: y + 1))
                        else { continue }
                    }
                    seen += distance / CGFloat(count)
                }
            }
            return (seen, length)
        }
        switch operation {
        case .dragDraw, .drawStrokes:
            var total: CGFloat = 0, seen: CGFloat = 0, complete = !paths.isEmpty
            for path in paths {
                let pixels = path.map(pixel)
                guard let first = pixels.first else { return nil }
                let line = coverage(pixels)
                total += line.length
                seen += line.seen
                // A blinking insertion caret can coincide with a short vertical drag.
                let caret = paths.count == 1 && line.length <= 24 * sy && pixels.allSatisfy { abs($0.x - first.x) <= 1 }
                complete = complete && !caret && line.length > 0 && line.seen >= line.length * 0.85 &&
                    endpoint(pixels) && endpoint(pixels.reversed())
            }
            if shortened, let plan = operation.drawingStrokes {
                // Include unsent segments in the denominator. A revised stroke
                // may split into two paths but never consumes an extra segment.
                var sent = paths.reduce(0) { $0 + max(0, $1.count - 1) }
                for stroke in plan {
                    for (a, b) in zip(stroke, stroke.dropFirst()) {
                        if sent > 0 { sent -= 1; continue }
                        total += hypot((b.x - a.x) * sx, (b.y - a.y) * sy)
                    }
                }
            }
            return Result(verified: complete && !shortened && seen >= 16,
                          percent: total > 0 ? min(100, Int(100 * seen / total)) : 0)
        case .marqueeSelect(let origin, let end, _, _):
            let a = pixel(origin), b = pixel(end)
            let corners = [a, CGPoint(x: b.x, y: a.y), b, CGPoint(x: a.x, y: b.y), a]
            return Result(verified: zip(corners, corners.dropFirst()).allSatisfy {
                let line = coverage([$0, $1])
                return line.length >= 20 && line.seen >= line.length * 0.4
            })
        case .resize(let start, let end, _, _):
            let a = pixel(start), b = pixel(end)
            // Trace a strip just inside the handle to the opposite edge. A move
            // preserves the strip length but shifts both boundaries together.
            func boundary(_ frame: CanvasPixels, _ p: CGPoint, _ axis: CGPoint, _ inset: CGPoint) -> CGFloat? {
                func sample(_ step: CGFloat) -> CGPoint {
                    CGPoint(x: p.x + inset.x + step * axis.x, y: p.y + inset.y + step * axis.y)
                }
                guard let handle = index(sample(0)), let inside = index(sample(12)), let outside = index(sample(-4)),
                      !contrast(frame, handle, frame, inside), contrast(frame, inside, frame, outside) else { return nil }
                for step in 13...max(13, max(w, h)) {
                    let point = sample(CGFloat(step))
                    if let i = index(point), !contrast(frame, inside, frame, i) { continue }
                    guard step >= 28 else { return nil }
                    return axis.x == 0 ? point.y : point.x
                }
                return nil
            }
            let directions = [CGPoint(x: 1, y: 0), CGPoint(x: -1, y: 0), CGPoint(x: 0, y: 1), CGPoint(x: 0, y: -1)]
            let movingAxes = [CGPoint(x: 1, y: 0), CGPoint(x: 0, y: 1)].filter { axis in
                abs(axis.x == 0 ? b.y - a.y : b.x - a.x) >= 3
            }
            func retainedBoundary(_ axis: CGPoint) -> Bool {
                return [-12.0, 12.0].contains { distance in
                    let inset = CGPoint(x: axis.y * distance, y: axis.x * distance)
                    guard let old = boundary(before, a, axis, inset), let new = boundary(after, b, axis, inset)
                    else { return false }
                    return abs(old - new) <= 1
                }
            }
            // For a corner drag both dimensions must retain their opposite edge.
            let resized = !movingAxes.isEmpty && movingAxes.allSatisfy { axis in
                retainedBoundary(axis) || retainedBoundary(CGPoint(x: -axis.x, y: -axis.y))
            }
            return Result(verified: resized && [a, b].allSatisfy { p in
                directions.contains { axis in
                    let q = CGPoint(x: p.x + 40 * axis.x, y: p.y + 40 * axis.y)
                    return coverage([p, q], edge: true).seen >= 28
                }
            })
        case .pan(let start, let end, _, _):
            // Changed texture must follow the requested displacement across the viewport.
            let dx = ((end.x - start.x) * sx).rounded(), dy = ((end.y - start.y) * sy).rounded()
            var changedCount = 0, matches = 0, stable = 0, regions = Set<Int>()
            var firstMatch: Int?
            var displacedTexture = false
            for y in 0..<32 {
                for x in 0..<32 {
                    let p = CGPoint(x: area.minX + (CGFloat(x) + 0.5) * area.width / 32,
                                    y: area.minY + (CGFloat(y) + 0.5) * area.height / 32)
                    guard let i = index(p), let j = index(CGPoint(x: p.x + dx, y: p.y + dy)) else { continue }
                    // Score both predicted and actual changes. Erasing an object
                    // leaves its predicted destination unchanged, which is a miss.
                    let predicted = contrast(before, i, before, j)
                    let observed = differs(j, j)
                    guard predicted || observed else {
                        stable += 1
                        continue
                    }
                    changedCount += 1
                    if predicted && observed && !differs(i, j) {
                        // A uniform background alone cannot establish displacement
                        // when the predicted object falls outside the overlap.
                        if let firstMatch {
                            displacedTexture = displacedTexture || contrast(after, firstMatch, after, j)
                        } else {
                            firstMatch = j
                        }
                        matches += 1
                        regions.insert(x / 8 + 4 * (y / 8))
                    }
                }
            }
            // A global palette swap can mimic a shift of repeating stripes.
            return Result(verified: stable >= 16 && displacedTexture && matches >= 32 && regions.count >= 4 &&
                          matches * 10 >= changedCount * 9)
        case .zoom: return Result(verified: false)
        }
    }
}

extension CanvasVerification {
    static func visible(_ area: CGRect, rows: [[String: Any]], scope: WindowCaptureScope, overlay: UInt32?) -> Bool {
        for row in rows {
            let id = row[kCGWindowNumber as String] as? UInt32
            let owner = row[kCGWindowOwnerPID as String] as? pid_t
            if let overlay, overlay > 0, id == overlay, owner == ProcessInfo.processInfo.processIdentifier { continue }
            guard let bounds = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            if id == scope.windowID { return owner == scope.pid && rect == scope.bounds }
            if rect.intersects(area) { return false }
        }
        return false
    }

    // An OS screenshot may outlive its deadline. Never wait for a cancelled
    // capture to finish, and never let its late result authorize another write.
    @MainActor static func bounded<T: Sendable>(_ authority: LiveExecutionAuthority,
        _ read: @escaping @MainActor () async -> T?) async -> T? {
        var result: T?
        var done = false
        let task = Task { @MainActor in
            result = await read()
            done = true
        }
        defer { task.cancel() }
        let deadline = ContinuousClock.now + .milliseconds(500)
        while !done && authority.isActive && !Task.isCancelled && ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        return done && ContinuousClock.now < deadline && authority.isActive && !Task.isCancelled ? result : nil
    }
}
