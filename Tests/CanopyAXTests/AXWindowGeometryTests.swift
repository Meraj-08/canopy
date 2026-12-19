import CoreGraphics
import Foundation
import Testing
@testable import CanopyAX
@testable import CanopyCore

@Suite("AXWindow multi-display geometry and placement verification")
struct AXWindowGeometryTests {
    // Left external 1080p @ 1x, Center MacBook notched Retina @ 2x (primary), Right 4K @ 2x
    private let primaryTop: CGFloat = 982
    private var leftDisplay: AXDisplayDescriptor {
        AXDisplayDescriptor(
            id: 101,
            cocoaBounds: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
            cocoaVisibleFrame: CGRect(x: -1920, y: 60, width: 1920, height: 995),
            primaryTop: primaryTop,
            scale: 1.0,
            isPrimary: false,
            spaceID: 1
        )
    }
    private var middleDisplay: AXDisplayDescriptor {
        AXDisplayDescriptor(
            id: 102,
            cocoaBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            cocoaVisibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 944),
            primaryTop: primaryTop,
            scale: 2.0,
            isPrimary: true,
            notchTopInset: 38,
            spaceID: 2
        )
    }
    private var rightDisplay: AXDisplayDescriptor {
        AXDisplayDescriptor(
            id: 103,
            cocoaBounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
            cocoaVisibleFrame: CGRect(x: 1512, y: 0, width: 1850, height: 1055),
            primaryTop: primaryTop,
            scale: 2.0,
            isPrimary: false,
            spaceID: 3
        )
    }

    @Test func mixedDPICocoaAXAndBackingPixelTransforms() {
        let displays = [leftDisplay, middleDisplay, rightDisplay]
        // Cocoa -> AX -> Cocoa involution across negative-origin and mixed-scale displays
        for display in displays {
            let axSample = CGRect(x: display.workArea.minX + 40, y: display.workArea.minY + 20, width: 500, height: 320)
            let cocoa = display.axToCocoa(axSample)
            let back = display.cocoaToAX(cocoa)
            #expect(back == axSample)

            let pixels = display.axToBackingPixels(axSample)
            #expect(pixels.width == axSample.width * display.scale)
            #expect(pixels.height == axSample.height * display.scale)
            let backFromPixels = display.backingPixelsToAX(pixels)
            #expect(backFromPixels == axSample)
        }
        // Negative origin and notch top inset check
        #expect(leftDisplay.bounds == CGRect(x: -1920, y: -98, width: 1920, height: 1080))
        #expect(middleDisplay.workArea.minY == 38)
    }

    @Test func monitorSelectionResolvesMiddleAndRejectsAmbiguousWithoutFallback() {
        let row = [leftDisplay, middleDisplay, rightDisplay]
        let win = CGRect(x: -1500, y: 100, width: 700, height: 500)

        #expect(AXWindowGeometry.resolveMonitor("middle monitor", windowFrame: win, in: row)?.id == 102)
        #expect(AXWindowGeometry.resolveMonitor("primary", windowFrame: win, in: row)?.id == 102)
        #expect(AXWindowGeometry.resolveMonitor("display 3", windowFrame: win, in: row)?.id == 103)
        // Multiple non-primary displays make "secondary" ambiguous -> nil (never falls back to primary)
        #expect(AXWindowGeometry.resolveMonitor("secondary", windowFrame: win, in: row) == nil)
        // Two displays have no middle monitor -> nil
        #expect(AXWindowGeometry.resolveMonitor("middle monitor", windowFrame: win, in: [leftDisplay, middleDisplay]) == nil)
        // Single primary display has no secondary -> nil
        #expect(AXWindowGeometry.resolveMonitor("secondary", windowFrame: win, in: [middleDisplay]) == nil)

        // L-shaped 3 displays -> middle is ambiguous -> nil
        let above = AXDisplayDescriptor(
            id: 104,
            cocoaBounds: CGRect(x: 0, y: 982, width: 1512, height: 900),
            cocoaVisibleFrame: CGRect(x: 0, y: 982, width: 1512, height: 875),
            primaryTop: primaryTop,
            scale: 1.0,
            isPrimary: false
        )
        #expect(AXWindowGeometry.resolveMonitor("middle monitor", windowFrame: win, in: [middleDisplay, rightDisplay, above]) == nil)

        // Fullscreen Space blocks target display without fallback
        let fullScreenMiddle = AXDisplayDescriptor(
            id: 102,
            cocoaBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            cocoaVisibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 944),
            primaryTop: primaryTop,
            scale: 2.0,
            isPrimary: true,
            notchTopInset: 38,
            isFullScreenSpace: true,
            spaceID: 9
        )
        #expect(AXWindowGeometry.resolveMonitor("middle monitor", windowFrame: win, in: [leftDisplay, fullScreenMiddle, rightDisplay]) == nil)
        #expect(AXWindowGeometry.resolveMonitor("display 1", windowFrame: win, in: row, requiredSpaceID: 99) == nil)
    }

    @Test func transitionStepsAndPostMoveVerification() throws {
        let displays = [leftDisplay, middleDisplay, rightDisplay]
        let original = CGRect(x: -1700, y: 0, width: 900, height: 800)
        let requested = try #require(AXWindowGeometry.targetFrame(position: "left half", in: middleDisplay, currentFrame: original))
        #expect(requested == CGRect(x: 0, y: 38, width: 756, height: 944))

        // Shrink width from 900 -> 756, move to (0, 38), grow height 800 -> 944, re-anchor (0, 38)
        let steps = AXWindowGeometry.transitionSteps(from: original, to: requested)
        #expect(steps == [
            .resize(CGSize(width: 756, height: 800)),
            .move(CGPoint(x: 0, y: 38)),
            .resize(CGSize(width: 756, height: 944)),
            .move(CGPoint(x: 0, y: 38))
        ])

        // Within 2pt tolerance -> verified
        let verified = AXWindowGeometry.verifyMovedFrame(
            requested: requested,
            actual: requested.offsetBy(dx: 1, dy: 1),
            original: original,
            targetDisplay: middleDisplay,
            displays: displays
        )
        #expect(verified == .verified(actual: requested.offsetBy(dx: 1, dy: 1), displayID: 102))

        // Clamped minimum width on target display -> partial (inverse recorded)
        let clamped = CGRect(x: 0, y: 38, width: 820, height: 944)
        let partial = AXWindowGeometry.verifyMovedFrame(
            requested: requested,
            actual: clamped,
            original: original,
            targetDisplay: middleDisplay,
            displays: displays
        )
        if case .partial(let actual, let id, _) = partial {
            #expect(actual == clamped)
            #expect(id == 102)
        } else {
            Issue.record("Expected partial placement result")
        }

        // Trapped under notch -> rejected
        let underNotch = CGRect(x: 0, y: 10, width: 756, height: 944)
        let notchRejected = AXWindowGeometry.verifyMovedFrame(
            requested: requested,
            actual: underNotch,
            original: original,
            targetDisplay: middleDisplay,
            displays: displays
        )
        if case .rejected = notchRejected {} else {
            Issue.record("Expected rejection for frame under notch")
        }

        // Landed on wrong display -> rejected
        let wrongDisplay = AXWindowGeometry.verifyMovedFrame(
            requested: requested,
            actual: CGRect(x: 1600, y: 100, width: 756, height: 944),
            original: original,
            targetDisplay: middleDisplay,
            displays: displays
        )
        if case .rejected = wrongDisplay {} else {
            Issue.record("Expected rejection when window landed on wrong display")
        }
    }
}
