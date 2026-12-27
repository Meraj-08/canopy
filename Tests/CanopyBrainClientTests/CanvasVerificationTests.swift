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

    @Test func rectangleBorderCannotProveInkAtBlankStart() throws {
        let path = [a, CGPoint(x: b.x, y: a.y)]
        let check = CanvasVerification(window: window, canvas: window, operation: .dragDraw(points: path), paths: [path])
        var bytes = Self.frame().bytes
        func paint(_ x: Int, _ y: Int, _ shade: UInt8) {
            let i = (y * 600 + x) * 4
            for c in 0..<3 { bytes[i + c] = shade }
        }
        for y in 92...108 {
            for x in 60...84 where x == 60 || x == 84 || y == 92 || y == 108 { paint(x, y, 128) }
        }
        let before = CanvasPixels(width: 600, height: 500, bytes: bytes)
        // Both vertical probes see gray, but the adjoining stroke is on white.
        for x in 84...280 { paint(x, 100, 0) }
        let after = CanvasPixels(width: 600, height: 500, bytes: bytes)
        let result = try #require(check.compare(before, after))
        #expect(result.percent >= 85)
        #expect(!result.verified)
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
