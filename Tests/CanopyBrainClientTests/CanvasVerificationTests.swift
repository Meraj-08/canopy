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
