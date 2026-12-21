import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

struct AdaptiveReviewEvidenceTests {
    @Test func adaptiveAXScopeResolvesOnlyOneOnScreenWindow() throws {
        let bounds = CGRect(x: 20, y: 20, width: 800, height: 600)
        let scope = WindowCaptureScope(pid: 12, bundle: "com.apple.finder", bounds: bounds)
        func row(id: UInt32, owner: Int32 = 12, layer: Int = 0) -> [String: Any] {
            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: owner,
             kCGWindowLayer as String: layer, kCGWindowBounds as String: ["X": 20, "Y": 20,
                                                                       "Width": 800, "Height": 600]]
        }
        func resolved(_ rows: [[String: Any]]) -> WindowCaptureScope? {
            VerifiedTarget.adaptiveAXScope(scope) { VerifiedTarget.resolve($0, rows: rows) }
        }
        #expect(scope.windowID == 0)
        let bound = try #require(resolved([row(id: 7), row(id: 8, owner: 13), row(id: 9, layer: 1)]))
        #expect(bound.windowID == 7)
        #expect(bound.bounds == bounds)
        #expect(resolved([row(id: 7), row(id: 8)]) == nil)
        #expect(resolved([row(id: 8, owner: 13)]) == nil)
        #expect(VerifiedTarget.resolve(bound, rows: [row(id: 8)]) == nil)
    }

    @Test func safariWebContentCannotStandInForAnApplicationControl() {
        #expect(VerifiedTarget.adaptiveLessonAncestry(["AXButton", "AXGroup", "AXToolbar", "AXWindow"]))
        #expect(!VerifiedTarget.adaptiveLessonAncestry(["AXButton", "AXGroup", "AXWebArea", "AXWindow"]))
        #expect(!VerifiedTarget.adaptiveLessonAncestry(["AXButton", "AXWindow", "AXWebArea", "AXWindow"]))
        #expect(!VerifiedTarget.adaptiveLessonAncestry(["AXButton", "AXToolbar"]))
    }
}
