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

    @Test func thinInkAndPartialCoverage() {
        let path = [[a, CGPoint(x: b.x, y: a.y)]]
        let check = CanvasVerification(window: window, canvas: window, operation: .dragDraw(points: path[0]), paths: path)
        let blank = Self.frame()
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
        let writing = CanvasVerification(window: window, canvas: window, operation: .drawStrokes(strokes: path),
            paths: path + [[b, CGPoint(x: a.x, y: b.y)]])
        #expect(writing.compare(blank, full)?.verified == false)
        #expect(writing.compare(blank, Self.frame { x, y in (y == 100 || y == 220) && (80...280).contains(x) })?.verified == true)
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
}
