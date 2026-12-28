import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

struct CanvasVerificationTests {
    static func frame(_ ink: (Int, Int) -> Bool = { _, _ in false }) -> CanvasPixels {
        var data = Data(repeating: 255, count: 600 * 500 * 4)
        for y in 0..<500 {
            for x in 0..<600 where ink(x, y) { data[(y * 600 + x) * 4] = 252 }
        }
        return CanvasPixels(width: 600, height: 500, bytes: data)
    }

    let window = CGRect(x: -450, y: 50, width: 300, height: 250)
    let a = CGPoint(x: -410, y: 100)
    let b = CGPoint(x: -310, y: 160)

    @Test(arguments: [1, 2], [false, true])
    func hardEdgedJoins(scale: Int, round: Bool) throws {
        // Coordinates are capture pixels, including the stopped stroke and its continuation.
        let bounds = CGRect(x: -450, y: 50, width: 600 / scale, height: 500 / scale)
        let tip = CGPoint(x: 100, y: 125), end = CGPoint(x: 258, y: 240)
        func point(_ pixel: CGPoint) -> CGPoint {
            CGPoint(x: bounds.minX + pixel.x / CGFloat(scale), y: bounds.minY + pixel.y / CGFloat(scale))
        }
        func draw(_ a: CGPoint, _ b: CGPoint, on image: CanvasPixels) -> CanvasPixels {
            var bytes = image.bytes
            let dx = b.x - a.x, dy = b.y - a.y
            let steps = Int(ceil(hypot(dx, dy) * (round ? 2 : 1)))
            for step in 0...steps {
                let t = CGFloat(step) / CGFloat(steps)
                let x = a.x + dx * t, y = a.y + dy * t
                let col = Int(x.rounded()), row = Int(y.rounded())
                if round {
                    for j in (row - 1)...(row + 1) {
                        for i in (col - 1)...(col + 1) where hypot(CGFloat(i) - x, CGFloat(j) - y) <= 1.5 {
                            bytes[(j * 600 + i) * 4] = 0
                        }
                    }
                } else {
                    bytes[(row * 600 + col) * 4] = 0
                }
            }
            return CanvasPixels(width: 600, height: 500, bytes: bytes)
        }
        let blank = Self.frame()
        for origin in [CGPoint(x: 80, y: 100), CGPoint(x: 65, y: 110),
                       CGPoint(x: 70, y: 165), CGPoint(x: 140, y: 95)] {
            let before = draw(origin, tip, on: blank)
            let after = draw(tip, end, on: before)
            for path in [[point(tip), point(end)], [point(end), point(tip)]] {
                let check = CanvasVerification(window: bounds, canvas: bounds,
                    operation: .dragDraw(points: path), paths: [path])
                #expect(check.compare(before, after)?.verified == true, "origin \(origin), path \(path)")
                let misplaced = draw(CGPoint(x: 100, y: 135), CGPoint(x: 258, y: 250), on: before)
                #expect(check.compare(before, misplaced)?.verified == false)
                func reject(_ x: Int, _ y: Int, _ value: UInt8) throws {
                    var bytes = after.bytes
                    bytes[(y * 600 + x) * 4] = value
                    let result = try #require(check.compare(before, CanvasPixels(width: 600, height: 500, bytes: bytes)))
                    #expect(result.percent >= 85)
                    #expect(!result.verified)
                }
                try reject(round ? 102 : 101, 126, 255)
                // Right flank at the first half-pixel probe.
                try reject(scale == 1 ? 102 : 105, scale == 1 ? 122 : 118, 128)
                if !round {
                    // An old edge in the empty corner cannot count as new ink.
                    let border = draw(CGPoint(x: 104, y: 120), CGPoint(x: 104, y: 127), on: before)
                    var bytes = after.bytes
                    for y in 120...126 { bytes[(y * 600 + 104) * 4] = 0 }
                    for shade: UInt8 in [0, 128, 255] {
                        bytes[(127 * 600 + 104) * 4] = shade
                        let painted = CanvasPixels(width: 600, height: 500, bytes: bytes)
                        #expect(check.compare(border, painted)?.verified == false)
                    }
                }
            }
        }
    }

    @Test func minimumInkCoverageAndCaret() throws {
        let blank = Self.frame()
        let caret = [a, CGPoint(x: a.x, y: a.y + 24)]
        let vertical = CanvasVerification(window: window, canvas: window, operation: .dragDraw(points: caret), paths: [caret])
        let blink = Self.frame { x, y in x == 80 && (100...148).contains(y) }
        let result = try #require(vertical.compare(blank, blink))
        #expect(result.percent == 100)
        #expect(!result.verified)

        for (length, missing) in [(15, 0), (100, 18)] {
            let path = [a, CGPoint(x: a.x + CGFloat(length) / 2, y: a.y)]
            let check = CanvasVerification(window: window, canvas: window, operation: .dragDraw(points: path), paths: [path])
            let after = Self.frame { x, y in
                y == 100 && (80...80 + length).contains(x) && !(110..<110 + missing).contains(x)
            }
            let result = try #require(check.compare(blank, after))
            #expect(result.percent == (missing == 0 ? 100 : 84))
            #expect(!result.verified)
        }
    }

    @Test(arguments: [1, 2]) func joinedEndpoints(scale: Int) {
        let bounds = CGRect(x: 0, y: 0, width: 300, height: 270)
        let start = CGPoint(x: 100, y: 125), end = CGPoint(x: 258, y: 240)
        let size = 300 * scale, height = 270 * scale
        func render(_ points: [CGPoint], width: CGFloat) -> CanvasPixels {
            var data = Data(repeating: 255, count: size * height * 4)
            // Round caps with a one-pixel antialiasing ramp, composited by darkest sample.
            let radius = width * CGFloat(scale) / 2
            for (a, b) in zip(points, points.dropFirst()) {
                let dx = (b.x - a.x) * CGFloat(scale), dy = (b.y - a.y) * CGFloat(scale)
                let steps = Int(ceil(hypot(dx, dy) * 2))
                for step in 0...steps {
                    let t = CGFloat(step) / CGFloat(steps)
                    let x = a.x * CGFloat(scale) + dx * t, y = a.y * CGFloat(scale) + dy * t
                    for row in Int(y - radius - 1)...Int(y + radius + 1) {
                        for col in Int(x - radius - 1)...Int(x + radius + 1) {
                            let distance = hypot(CGFloat(col) - x, CGFloat(row) - y)
                            let shade = UInt8(255 * min(1, max(0, distance - radius + 0.5)))
                            let i = (row * size + col) * 4
                            data[i] = min(data[i], shade)
                        }
                    }
                }
            }
            return CanvasPixels(width: size, height: height, bytes: data)
        }
        for width: CGFloat in [1, 4] {
            for previous in [CGPoint(x: 80, y: 100), CGPoint(x: 40, y: 125), CGPoint(x: 100, y: 50)] {
                let before = render([previous, start], width: width)
                let after = render([previous, start, end], width: width)
                for path in [[start, end], [end, start]] {
                    let check = CanvasVerification(window: bounds, canvas: bounds,
                        operation: .dragDraw(points: path), paths: [path])
                    #expect(check.compare(before, after)?.verified == true, "width \(width), \(previous), \(path)")
                }
            }
            let apex = CGPoint(x: 245, y: 60)
            let check = CanvasVerification(window: bounds, canvas: bounds,
                operation: .drawStrokes(strokes: [[start, end]]),
                paths: [CanvasStrokePlanner.streamingWaypoints([start, end])])
            let open = render([start, apex, end], width: width)
            let closed = render([start, apex, end, start], width: width)
            #expect(check.compare(open, closed)?.verified == true, "triangle width \(width)")
        }
    }

    @Test(arguments: [1, 2], [false, true])
    func joinBackground(scale: Int, vertical: Bool) throws {
        let bounds = CGRect(x: 0, y: 0, width: 600 / scale, height: 500 / scale)
        let flank = 4 * scale, length = 100 * scale
        func point(_ x: Int, _ y: Int) -> CGPoint {
            CGPoint(x: 40 * scale + (vertical ? y : x), y: 50 * scale + (vertical ? x : y))
        }
        let path = [0, length].map { distance in
            let p = point(distance, 0)
            return CGPoint(x: p.x / CGFloat(scale), y: p.y / CGFloat(scale))
        }
        func check(_ name: String, drawFrom: Int, expected: Bool = false,
                   shade: (Int, Int) -> UInt8) throws {
            var bytes = Data(repeating: 255, count: 600 * 500 * 4)
            func paint(_ x: Int, _ y: Int, _ value: UInt8) {
                let p = point(x, y)
                let i = (Int(p.y) * 600 + Int(p.x)) * 4
                for c in 0..<3 { bytes[i + c] = value }
            }
            for y in -2 * flank...2 * flank {
                for x in -3 * flank...3 * flank { paint(x, y, shade(x, y)) }
            }
            let before = CanvasPixels(width: 600, height: 500, bytes: bytes)
            for x in drawFrom...length { paint(x, 0, 0) }
            let after = CanvasPixels(width: 600, height: 500, bytes: bytes)
            for points in [path, Array(path.reversed())] {
                let verifier = CanvasVerification(window: bounds, canvas: bounds,
                    operation: .dragDraw(points: points), paths: [points])
                let result = try #require(verifier.compare(before, after))
                #expect(result.percent >= 85, "\(name)")
                #expect(result.verified == expected, "\(name) \(points)")
            }
        }
        // At 2x the gray box spans (60,92)...(84,108), enclosing the blank (80,100).
        try check("rectangle", drawFrom: flank / 2) { x, y in
            let side = x == -10 * scale || x == flank / 2
            let edge = abs(y) == flank && (-10 * scale...flank / 2).contains(x)
            return (side && abs(y) <= flank) || edge ? 128 : 255
        }
        try check("circle", drawFrom: flank) { x, y in
            abs(hypot(Double(x), Double(y)) - Double(flank)) < 0.5 ? 128 : 255
        }
        try check("C", drawFrom: flank / 2) { x, y in
            (x == -flank && abs(y) <= flank) || (abs(y) == flank && abs(x) <= flank) ? 128 : 255
        }
        try check("parallel lines", drawFrom: flank / 2) { _, y in abs(y) == flank ? 128 : 255 }
        try check("blank inside box", drawFrom: flank) { x, y in
            abs(y) <= flank && (abs(x) <= 1 || x == flank || (abs(y) == flank && (0...flank).contains(x))) ? 128 : 255
        }
        try check("outward from box", drawFrom: 2, expected: true) { x, y in
            abs(y) <= flank && (abs(x) <= 1 || x == -flank || (abs(y) == flank && (-flank...0).contains(x))) ? 0 : 255
        }
        try check("different fill across gap", drawFrom: flank) { x, _ in
            if abs(x) <= 1 { return 0 }
            return (2..<flank).contains(x) ? 180 : 255
        }
        for gradient in [false, true] {
            try check(gradient ? "gradient" : "texture", drawFrom: 2) { x, _ in
                if abs(x) <= 1 { return 0 }
                guard (3...flank).contains(x) else { return 255 }
                return gradient ? UInt8(180 + x) : (x.isMultiple(of: 2) ? 255 : 128)
            }
        }
    }

    @Test func joinsRequireContinuousNewInk() throws {
        let end = CGPoint(x: b.x, y: a.y)
        let path = [a, end]
        let check = CanvasVerification(window: window, canvas: window, operation: .dragDraw(points: path), paths: [path])
        func ends(_ x: Int, _ y: Int) -> Bool { (abs(x - 80) <= 2 || abs(x - 280) <= 2) && abs(y - 100) <= 20 }
        let before = Self.frame(ends)
        func line(_ range: ClosedRange<Int>) -> CanvasPixels {
            Self.frame { x, y in ends(x, y) || (y == 100 && range.contains(x)) }
        }
        let full = line(80...280)
        #expect(check.compare(before, full)?.verified == true)
        for partial in [line(84...280), line(80...276)] {
            let result = try #require(check.compare(before, partial))
            #expect(result.percent >= 85)
            #expect(!result.verified)
        }
        let nearby = Self.frame { x, y in ends(x, y) && y != 100 }
        #expect(check.compare(nearby, Self.frame { x, y in
            (ends(x, y) && y != 100) || (y == 100 && (83...277).contains(x))
        })?.verified == false)
        for unchanged in [Self.frame(), before, full] {
            #expect(check.compare(unchanged, unchanged)?.verified == false)
        }
        #expect(check.compare(full, before)?.verified == false)
        #expect(check.compare(before, Self.frame { x, y in ends(x, y) || y < 15 })?.verified == false)
        #expect(check.compare(before, Self.frame { x, y in ends(x, y) || y == 104 })?.verified == false)
        // High coverage alone cannot bridge an arbitrarily long retrace.
        let overlap = Self.frame { x, y in ends(x, y) || (y == 100 && (80...92).contains(x)) }
        let retrace = try #require(check.compare(overlap, full))
        #expect(retrace.percent >= 85)
        #expect(!retrace.verified)

        // A short join can lose too much coverage to the two old strokes.
        let short = [a, CGPoint(x: a.x + 15, y: a.y)]
        let shortCheck = CanvasVerification(window: window, canvas: window,
            operation: .dragDraw(points: short), paths: [short])
        func caps(_ x: Int, _ y: Int) -> Bool { (abs(x - 80) <= 4 || abs(x - 110) <= 4) && abs(y - 100) <= 4 }
        let joined = Self.frame { x, y in caps(x, y) || (y == 100 && (80...110).contains(x)) }
        let result = try #require(shortCheck.compare(Self.frame(caps), joined))
        #expect(result.percent < 85)
        #expect(!result.verified)
    }

    @Test func fullFillNearCanvasTopIsNotInk() throws {
        let canvas = window.insetBy(dx: 10, dy: 10)
        let start = CGPoint(x: canvas.minX + 30, y: canvas.minY + 3)
        let path = [start, CGPoint(x: start.x + 100, y: start.y)]
        let check = CanvasVerification(window: window, canvas: canvas, operation: .dragDraw(points: path), paths: [path])
        // At 2x the upper flank lands above the canvas, inside the untouched window margin.
        let fill = Self.frame { x, y in (20..<580).contains(x) && (20..<480).contains(y) }
        let result = try #require(check.compare(Self.frame(), fill))
        #expect(!result.verified)
        #expect(result.percent == 0)
    }

    @Test func thinInkAndPartialCoverage() {
        let path = [[a, CGPoint(x: b.x, y: a.y)]]
        let check = CanvasVerification(window: window, canvas: window, operation: .dragDraw(points: path[0]), paths: path)
        let blank = Self.frame()
        #expect(check.compare(blank, CanvasPixels(width: 500, height: 600, bytes: blank.bytes)) == nil)
        let half = Self.frame { x, y in y == 100 && (80..<180).contains(x) }
        let full = Self.frame { x, y in y == 100 && (80..<280).contains(x) }
        #expect(check.compare(blank, full)?.verified == true)
        let partial = check.compare(blank, half)
        #expect(partial?.verified == false)
        #expect((48...51).contains(partial?.percent ?? -1))
        for other in [
            Self.frame { x, y in y == 110 || x == 225 },
            Self.frame { x, y in (75...285).contains(x) && (85...115).contains(y) },
            Self.frame { x, y in abs(y - 100) < 6 && (abs(x - 80) < 6 || abs(x - 280) < 6) }
        ] { #expect(check.compare(blank, other)?.verified == false) }
        let strokes = path + [[b, CGPoint(x: a.x, y: b.y)]]
        let writing = CanvasVerification(window: window, canvas: window, operation: .drawStrokes(strokes: strokes),
                                         paths: strokes.map(CanvasStrokePlanner.streamingWaypoints))
        #expect(writing.compare(blank, full)?.verified == false)
        #expect(writing.compare(blank, Self.frame { x, y in (y == 100 || y == 220) && (80...280).contains(x) })?.verified == true)
    }

    @Test func missingTailAndCaretAreAmbiguous() {
        let blank = Self.frame()
        func verified(_ end: CGPoint, _ after: CanvasPixels) -> Bool {
            let path = [a, end]
            let check = CanvasVerification(window: window, canvas: window, operation: .dragDraw(points: path), paths: [path])
            return check.compare(blank, after)?.verified == true
        }
        #expect(!verified(CGPoint(x: b.x, y: a.y), Self.frame { x, y in y == 100 && (80..<265).contains(x) }))
        #expect(!verified(CGPoint(x: a.x, y: a.y + 16), Self.frame { x, y in x == 80 && (100..<132).contains(y) }))
    }

    @Test func unrelatedChangesNeverVerify() {
        let strokes = [[a, CGPoint(x: b.x, y: a.y)], [b, CGPoint(x: a.x, y: b.y)]]
        let operations: [(String, CanvasOperation)] = [
            ("draw", .dragDraw(points: strokes[0])), ("handwriting", .drawStrokes(strokes: strokes)),
            ("pan", .pan(start: a, end: b)), ("resize", .resize(handleStart: a, handleEnd: b)),
            ("marquee", .marqueeSelect(origin: a, end: b))
        ]
        func border(_ x: Int, _ y: Int) -> Bool {
            ([80, 280].contains(x) && (100...220).contains(y)) ||
                ([100, 220].contains(y) && (80...280).contains(x))
        }
        let blank = Self.frame()
        let outline = Self.frame(border)
        var recolored = outline.bytes
        for i in stride(from: 0, to: recolored.count, by: 4) where recolored[i] == 252 { recolored[i] = 128 }
        let square = Self.frame { x, y in (21...80).contains(x) && (41...100).contains(y) }
        let cases: [(String, CanvasPixels, CanvasPixels)] = [
            ("object disappears", outline, blank),
            ("move instead of resize", square, Self.frame { (221...280).contains($0) && (161...220).contains($1) }),
            ("another object changes", square, Self.frame { x, y in
                (x > 400 && y > 320) || ((21...80).contains(x) && (41...100).contains(y))
            }),
            ("whole canvas repaints", blank, Self.frame { _, _ in true }),
            ("theme inversion", Self.frame { x, _ in (x / 200).isMultiple(of: 2) },
                Self.frame { x, _ in !(x / 200).isMultiple(of: 2) }),
            ("outline recolored", outline, CanvasPixels(width: 600, height: 500, bytes: recolored)),
            // A 3x zoom lands on the requested corner and preserves only the top edge.
            ("zoom", square, Self.frame { (101...280).contains($0) && (41...220).contains($1) }),
            ("undo earlier edit", Self.frame { x, y in border(x, y) || x > 450 }, Self.frame { x, _ in x > 450 }),
            ("selection handles only", blank, Self.frame { x, y in
                (abs(x - 80) < 6 || abs(x - 280) < 6) && (abs(y - 100) < 6 || abs(y - 220) < 6)
            })
        ]
        for (name, operation) in operations {
            let check = CanvasVerification(window: window, canvas: window, operation: operation,
                                           paths: operation.drawingStrokes ?? [])
            for (change, before, after) in cases {
                let verified = check.compare(before, after)?.verified
                #expect(verified == false, "\(name) accepted \(change)")
            }
        }
    }

    @Test func panRequiresDisplacedContent() {
        let pan = CanvasVerification(window: window, canvas: window,
            operation: .pan(start: a, end: CGPoint(x: a.x + 75, y: a.y)), paths: [])
        let original = Self.frame { x, y in (200...330).contains(x) && (50...450).contains(y) }
        let moved = Self.frame { x, y in (350...480).contains(x) && (50...450).contains(y) }
        #expect(pan.compare(original, Self.frame())?.verified == false)
        #expect(pan.compare(original, moved)?.verified == true)
        let clipped = Self.frame { x, y in (450...590).contains(x) && (50...450).contains(y) }
        #expect(pan.compare(clipped, Self.frame())?.verified == false)
    }

    @Test func resizeRequiresDimensionChange() {
        let resize = CanvasVerification(window: window, canvas: window,
            operation: .resize(handleStart: a, handleEnd: b), paths: [])
        let original = Self.frame { x, y in (21...80).contains(x) && (41...100).contains(y) }
        let moved = Self.frame { x, y in (221...280).contains(x) && (161...220).contains(y) }
        let enlarged = Self.frame { x, y in (21...280).contains(x) && (41...220).contains(y) }
        #expect(resize.compare(original, moved)?.verified == false)
        #expect(resize.compare(original, enlarged)?.verified == true)
        let reverse = CanvasVerification(window: window, canvas: window,
            operation: .resize(handleStart: b, handleEnd: a), paths: [])
        #expect(reverse.compare(moved, original)?.verified == false)
        #expect(reverse.compare(enlarged, original)?.verified == true)
    }

    @Test func gestureSpecificChanges() {
        func check(_ operation: CanvasOperation, _ before: CanvasPixels, _ after: CanvasPixels) {
            let test = CanvasVerification(window: window, canvas: window, operation: operation, paths: [])
            #expect(test.compare(before, after)?.verified == true)
            #expect(test.compare(before, before)?.verified == false)
            #expect(test.compare(before, Self.frame { x, y in x > 320 && y < 70 })?.verified == false)
        }
        let blank = Self.frame()
        check(.marqueeSelect(origin: a, end: b), blank, Self.frame { x, y in
            ([80,280].contains(x) && (100...220).contains(y)) || ([100,220].contains(y) && (80...280).contains(x))
        })
        check(.resize(handleStart: a, handleEnd: b),
              Self.frame { x, y in x <= 80 && y <= 100 }, Self.frame { x, y in x <= 280 && y <= 220 })
        func pattern(_ x: Int, _ y: Int) -> Bool { (x / 7 + y / 9).isMultiple(of: 3) }
        check(.pan(start: a, end: b), Self.frame(pattern), Self.frame { pattern($0 - 200, $1 - 120) })
    }

    @Test func pipIsTheOnlyAllowedCover() {
        let scope = WindowCaptureScope(pid: 123, bundle: "fixture", windowID: 51, bounds: window, display: nil)
        func row(_ id: UInt32, _ pid: pid_t, _ frame: CGRect) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
             kCGWindowBounds as String: frame.dictionaryRepresentation]
        }
        let pip = row(42, ProcessInfo.processInfo.processIdentifier, CGRect(origin: a, size: CGSize(width: 12, height: 12)))
        let target = row(51, 123, window)
        func visible(_ rows: [[String: Any]]) -> Bool {
            CanvasVerification.visible(window, rows: rows, scope: scope, overlay: 42)
        }
        #expect(visible([pip, target]))
        #expect(!visible([row(42, 999, window), target]))
        #expect(!visible([pip, row(87, 123, CGRect(origin: b, size: CGSize(width: 4, height: 4))), target]))
        #expect(!visible([row(51, 123, window.offsetBy(dx: 1, dy: 0))]))
        #expect(!visible([row(51, 123, window.insetBy(dx: 1, dy: 0))]))
        #expect(!visible([pip]))
    }

    @MainActor @Test func stalledCaptureIsBounded() async {
        let authority = LiveExecutionAuthority(mode: .drive)
        #expect(authority.admit { { true } })
        let result = await CanvasVerification.bounded(authority) {
            try? await Task.sleep(for: .seconds(5))
            return true
        }
        #expect(result == nil)
    }
}
