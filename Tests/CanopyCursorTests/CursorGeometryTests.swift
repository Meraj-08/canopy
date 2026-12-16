import Testing
import Foundation
import CoreGraphics
@testable import CanopyCursor

struct CursorGeometryTests {
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @Test func testMixedDisplayOriginsAndEdges() throws {
        let left = CGRect(x: -1280, y: -120, width: 1280, height: 1024)
        let above = CGRect(x: 0, y: 900, width: 1920, height: 1080)
        for screen in [primary, left, above] {
            for x in [screen.minX + 1, screen.midX, screen.maxX - 1] {
                for y in [screen.minY + 1, screen.midY, screen.maxY - 1] {
                    let rect = CGRect(x: x - 1, y: primary.maxY - y - 1, width: 2, height: 2)
                    let hit = try #require(CursorPlacement.resolve(axFrame: rect, screens: [primary, left, above]))
                    #expect(screen.contains(hit.frame))
                    #expect(hit.frame.minX + hit.tip.x == x)
                    #expect(hit.frame.minY + hit.tip.y == y)
                }
            }
        }
    }

    @Test func testPartialTargetUsesVisiblePart() throws {
        let hit = try #require(CursorPlacement.resolve(
            axFrame: CGRect(x: -200, y: 10, width: 210, height: 40), screens: [primary]))
        #expect(hit.frame.minX + hit.tip.x == 5)
        #expect(hit.frame.minY + hit.tip.y == 870)
    }

    @Test func testInvalidOrInvisibleTarget() {
        for rect in [CGRect.zero, .null, .infinite, CGRect(x: 1500, y: 10, width: 50, height: 40),
                     CGRect(x: CGFloat.nan, y: 0, width: 50, height: 40)] {
            #expect(CursorPlacement.resolve(axFrame: rect, screens: [primary]) == nil)
        }
        #expect(CursorPlacement.resolve(axFrame: primary, screens: []) == nil)
    }
}
