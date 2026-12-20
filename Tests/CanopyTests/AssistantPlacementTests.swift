import CoreGraphics
import Testing
@testable import Canopy

struct AssistantPlacementTests {
    @Test func expandingAndContractingPreserveTopCenter() {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = CGRect(x: 0, y: 50, width: 1440, height: 826)
        for size in [CGSize(width: 72, height: 57), CGSize(width: 92, height: 79), CGSize(width: 446, height: 166)] {
            let frame = AssistantPlacement.frame(size: size, display: display, visible: visible, safeTopInset: 0)
            #expect(frame.size == size)
            #expect(frame.midX == 720)
            #expect(frame.maxY == 871)
        }
    }

    @Test func notchAndAsymmetricDockUseSafeTopAndPhysicalDisplayCenter() {
        let display = CGRect(x: -1728, y: 260, width: 1728, height: 1117)
        let visible = CGRect(x: -1648, y: 260, width: 1648, height: 1117)
        let frame = AssistantPlacement.frame(size: CGSize(width: 440, height: 180), display: display,
                                             visible: visible, safeTopInset: 37)
        #expect(frame.midX == -864)
        #expect(frame.maxY == 1335)
    }
}
