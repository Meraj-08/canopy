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
        func differs(_ i: Int, _ j: Int) -> Bool {
            for c in 0..<3 where abs(Int(before.bytes[i + c]) - Int(after.bytes[j + c])) >= 2 { return true }
            return false
        }
        func changed(_ p: CGPoint) -> Bool {
            guard let i = index(p) else { return false }
            return differs(i, i)
        }
        func near(_ p: CGPoint) -> Bool {
            changed(p) || changed(CGPoint(x: p.x - 1, y: p.y)) || changed(CGPoint(x: p.x + 1, y: p.y)) ||
                changed(CGPoint(x: p.x, y: p.y - 1)) || changed(CGPoint(x: p.x, y: p.y + 1))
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
                    func hit(_ offset: CGFloat) -> Bool {
                        changed(CGPoint(x: x - offset * dy / distance, y: y + offset * dx / distance))
                    }
                    guard near(CGPoint(x: x, y: y)) || hit(-1) || hit(1) else { continue }
                    let flank = max(4, sx * 4)
                    if edge ? hit(-flank) != hit(flank) : !(hit(-flank) && hit(flank)) {
                        seen += distance / CGFloat(count)
                    }
                }
            }
            return (seen, length)
        }
        switch operation {
        case .dragDraw, .drawStrokes:
            var total: CGFloat = 0, seen: CGFloat = 0, complete = !paths.isEmpty
            for path in paths {
                let pixels = path.map(pixel)
                guard let first = pixels.first, let last = pixels.last else { return nil }
                let line = coverage(pixels)
                total += line.length
                seen += line.seen
                // A blinking insertion caret can coincide with a short vertical drag.
                let caret = paths.count == 1 && line.length <= 24 * sy && pixels.allSatisfy { abs($0.x - first.x) <= 1 }
                complete = complete && !caret && near(first) && near(last) &&
                    line.length > 0 && line.seen >= line.length * 0.85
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
            // Require an edge extending beyond the handle at both positions.
            return Result(verified: [pixel(start), pixel(end)].allSatisfy { p in
                [CGPoint(x: 40, y: 0), CGPoint(x: -40, y: 0), CGPoint(x: 0, y: 40), CGPoint(x: 0, y: -40)]
                    .contains { coverage([p, CGPoint(x: p.x + $0.x, y: p.y + $0.y)], edge: true).seen >= 28 }
            })
        case .pan(let start, let end, _, _):
            // Changed texture must follow the requested displacement across the viewport.
            let dx = ((end.x - start.x) * sx).rounded(), dy = ((end.y - start.y) * sy).rounded()
            var changedCount = 0, matches = 0, regions = Set<Int>()
            for y in 0..<32 {
                for x in 0..<32 {
                    let p = CGPoint(x: area.minX + (CGFloat(x) + 0.5) * area.width / 32,
                                    y: area.minY + (CGFloat(y) + 0.5) * area.height / 32)
                    guard let i = index(p), let j = index(CGPoint(x: p.x + dx, y: p.y + dy)), differs(j, j) else { continue }
                    changedCount += 1
                    if !differs(i, j) {
                        matches += 1
                        regions.insert(x / 8 + 4 * (y / 8))
                    }
                }
            }
            return Result(verified: matches >= 32 && regions.count >= 4 && matches * 10 >= changedCount * 9)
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
