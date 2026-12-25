import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Multi-display coordinate transforms, monitor placement, and frame verification")
struct MultiDisplayPlacementTests {
    // 3-display mixed-DPI setup:
    // 1. Left external 1080p @ 1.0x (negative X, shifted above/below primary)
    // 2. Middle MacBook Pro 14" Retina @ 2.0x with notch (38pt top inset) and bottom Dock (64pt)
    // 3. Right external 4K scaled @ 1.5x (right Dock 70pt)
    private let primaryTop: CGFloat = 982

    private var leftDisplay: WindowDisplay {
        WindowDisplay(
            cocoaBounds: CGRect(x: -1920, y: -98, width: 1920, height: 1080),
            visible: CGRect(x: -1920, y: -98, width: 1920, height: 1055),
            primaryTop: primaryTop,
            id: 11,
            scale: 1.0,
            rotationDegrees: 0,
            isPrimary: false,
            activeSpace: DisplaySpaceContext(spaceID: 101)
        )
    }

    private var middleNotchedPrimary: WindowDisplay {
        WindowDisplay(
            cocoaBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            // Visible frame without notch correction; notchTopInset must clamp workArea below 38pt.
            visible: CGRect(x: 0, y: 64, width: 1512, height: 894),
            primaryTop: primaryTop,
            id: 12,
            scale: 2.0,
            rotationDegrees: 0,
            isPrimary: true,
            notchTopInset: 38,
            auxiliaryTopLeft: CGRect(x: 0, y: 944, width: 650, height: 38),
            auxiliaryTopRight: CGRect(x: 862, y: 944, width: 650, height: 38),
            activeSpace: DisplaySpaceContext(spaceID: 102)
        )
    }

    private var rightExternal: WindowDisplay {
        WindowDisplay(
            cocoaBounds: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visible: CGRect(x: 1512, y: 0, width: 2490, height: 1415),
            primaryTop: primaryTop,
            id: 13,
            scale: 1.5,
            rotationDegrees: 0,
            isPrimary: false,
            activeSpace: DisplaySpaceContext(spaceID: 103)
        )
    }

    @Test func mixedDPIAndNotchAndMenuBarAndRotationTransforms() {
        let displays = [leftDisplay, middleNotchedPrimary, rightExternal]
        #expect(leftDisplay.bounds == CGRect(x: -1920, y: 0, width: 1920, height: 1080))
        #expect(leftDisplay.workArea == CGRect(x: -1920, y: 25, width: 1920, height: 1055))

        // Notch clamps top workArea to >= 38pt (even though raw visibleFrame ended at y=958 -> axY=24)
        #expect(middleNotchedPrimary.workArea == CGRect(x: 0, y: 38, width: 1512, height: 880))
        #expect(middleNotchedPrimary.safeAreaInsets.hasNotch)
        #expect(middleNotchedPrimary.safeAreaInsets.top == 38)
        #expect(middleNotchedPrimary.safeAreaInsets.bottom == 64)
        #expect(middleNotchedPrimary.safeAreaInsets.auxiliaryTopLeft == CGRect(x: 0, y: 0, width: 650, height: 38))

        // Right display extends above primary (cocoa maxY=1440 > primaryTop=982 -> negative AX Y)
        #expect(rightExternal.bounds == CGRect(x: 1512, y: -458, width: 2560, height: 1440))
        #expect(rightExternal.workArea == CGRect(x: 1512, y: -433, width: 2490, height: 1415))

        // Round-trip Cocoa <-> AX <-> Backing Pixels across all displays and rotations
        for rotation in [0, 90, 180, 270] {
            let rotated = WindowDisplay(
                cocoaBounds: CGRect(x: 0, y: 0, width: 1200, height: 800),
                visible: CGRect(x: 0, y: 40, width: 1200, height: 735),
                primaryTop: 800,
                id: 99,
                scale: 2.0,
                rotationDegrees: rotation
            )
            let axRect = CGRect(x: 100, y: 60, width: 320, height: 180)
            let cropOrigin = CGPoint(x: 40, y: 50)
            let pixels = rotated.axToBackingPixels(axRect, cropOriginPx: cropOrigin)
            let recovered = rotated.backingPixelsToAX(pixels, cropOriginPx: cropOrigin)
            #expect(abs(recovered.minX - axRect.minX) < 1e-6)
            #expect(abs(recovered.minY - axRect.minY) < 1e-6)
            #expect(abs(recovered.width - axRect.width) < 1e-6)
            #expect(abs(recovered.height - axRect.height) < 1e-6)
        }

        // Mixed-DPI mapping from 2.0x Retina pixel rect onto 1.0x left external display
        let retinaPixels = middleNotchedPrimary.axToBackingPixels(
            CGRect(x: 0, y: 38, width: 756, height: 440)
        )
        #expect(retinaPixels == CGRect(x: 0, y: 76, width: 1512, height: 880))
        let mappedOnLeft = DisplayCoordinateTransform.mapBackingPixelRect(
            retinaPixels,
            from: middleNotchedPrimary,
            to: leftDisplay
        )
        #expect(mappedOnLeft == CGRect(x: -1920, y: 25, width: 960, height: 528))

        // Deterministic topology revision changes on display or Space reconfiguration
        let rev1 = WindowDisplay.topologyRevision(for: displays)
        let rev2 = WindowDisplay.topologyRevision(for: displays)
        #expect(rev1 == rev2)
        let movedRight = WindowDisplay(
            cocoaBounds: CGRect(x: 1512, y: 0, width: 2560, height: 1440),
            visible: CGRect(x: 1512, y: 0, width: 2490, height: 1415),
            primaryTop: primaryTop,
            id: 13,
            scale: 2.0,
            activeSpace: DisplaySpaceContext(spaceID: 103)
        )
        #expect(WindowDisplay.topologyRevision(for: [leftDisplay, middleNotchedPrimary, movedRight]) != rev1)
    }

    /// A layered canvas shown in a window on each display. The same canvas point
    /// must reach the same place in the window, whatever the scale or origin.
    @Test func reviewedPointsLandOnTheCanvasOfEveryDisplay() throws {
        func preview(_ window: CGRect, on display: WindowDisplay, imageScale: CGFloat, from: CGPoint, to: CGPoint) throws -> GesturePreview? {
            let geometry = DisplayGeometry(id: display.id, widthPt: display.bounds.width, heightPt: display.bounds.height,
                                           scale: display.scale, originX: display.bounds.minX, originY: display.bounds.minY)
            let scope = WindowCaptureScope(pid: 55, bundle: "com.apple.finder", windowID: 21, bounds: window, display: geometry)
            let size = CGSize(width: window.width * imageScale, height: window.height * imageScale)
            let frame = CapturedObservationFrame(seq: 8, jpeg: Data(), captureGeneration: 2, scope: scope,
                                                 timestamp: 10, imageSizePx: size)
            let wire: [String: Any] = ["cmd_id": "trial", "kind": "reviewed_drag", "args": [
                "target": "cover.psd", "expect": "Exports", "x": Int(from.x * imageScale), "y": Int(from.y * imageScale),
                "dx": Int(to.x * imageScale), "dy": Int(to.y * imageScale)]]
            return GesturePreview(try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire)),
                                  frame: frame)
        }
        let start = CGPoint(x: 300, y: 126), end = CGPoint(x: 300, y: 392)
        for display in [leftDisplay, middleNotchedPrimary, rightExternal] {
            // Also at the far corner, where a wrong origin or scale leaves the display.
            let area = display.workArea
            for origin in [area.origin, CGPoint(x: area.maxX - 600, y: area.maxY - 450)] {
                let window = CGRect(origin: origin, size: CGSize(width: 600, height: 450))
                for imageScale in [1.0, display.scale, 0.5] as [CGFloat] {
                    let points = try #require(try preview(window, on: display, imageScale: imageScale, from: start, to: end)?.points)
                    #expect(points == [CGPoint(x: window.minX + 300, y: window.minY + 126),
                                       CGPoint(x: window.minX + 300, y: window.minY + 392)])
                    #expect(points.allSatisfy(display.bounds.contains))
                }
            }
            // The window is described with another display, or is dragged across an edge.
            let across = CGRect(x: display.bounds.maxX - 300, y: area.minY, width: 600, height: 450)
            #expect(try preview(across, on: display, imageScale: 1, from: start, to: end) == nil)
        }
        let onRight = CGRect(x: 1600, y: -400, width: 600, height: 450)
        #expect(try preview(onRight, on: leftDisplay, imageScale: 1, from: start, to: end) == nil)
        #expect(try preview(onRight, on: middleNotchedPrimary, imageScale: 1, from: start, to: end) == nil)
    }

    @Test func monitorRelativePlacementAndZeroFallbackOnAmbiguity() throws {
        let threeDisplays = [leftDisplay, middleNotchedPrimary, rightExternal]
        let initial = CGRect(x: -1600, y: 100, width: 700, height: 500)

        let middleLeftHalf = try #require(
            WindowDisplay.resolveDestination("left half on middle monitor", window: initial, displays: threeDisplays)
        )
        #expect(middleLeftHalf.display.id == 12)
        #expect(middleLeftHalf.frame == CGRect(x: 0, y: 38, width: 756, height: 880))

        let rightMonitorRightHalf = try #require(
            WindowDisplay.resolveDestination("right half on right monitor", window: initial, displays: threeDisplays)
        )
        #expect(rightMonitorRightHalf.display.id == 13)
        #expect(rightMonitorRightHalf.frame == CGRect(x: 1512 + 1245, y: -433, width: 1245, height: 1415))

        let primaryCenter = try #require(
            WindowDisplay.resolveDestination("center on primary", window: initial, displays: threeDisplays)
        )
        #expect(primaryCenter.display.id == 12)

        let topHalfLeft = try #require(
            WindowDisplay.resolveDestination("top half on left monitor", window: initial, displays: threeDisplays)
        )
        #expect(topHalfLeft.frame == CGRect(x: -1920, y: 25, width: 1920, height: 527.5))

        let bottomHalfLeft = try #require(
            WindowDisplay.resolveDestination("bottom half on display 1", window: initial, displays: threeDisplays)
        )
        #expect(bottomHalfLeft.frame == CGRect(x: -1920, y: 552.5, width: 1920, height: 527.5))

        // Two monitors: secondary is unambiguous; middle monitor MUST fail with zero fallback
        let twoDisplays = [middleNotchedPrimary, leftDisplay]
        let secondaryLeft = try #require(
            WindowDisplay.resolveDestination("left half on secondary", window: initial, displays: twoDisplays)
        )
        #expect(secondaryLeft.display.id == 11)
        #expect(WindowDisplay.destination("left half on middle monitor", window: initial, displays: twoDisplays) == nil)

        // Three monitors: "secondary" is ambiguous -> nil (no fallback to first secondary or primary)
        #expect(WindowDisplay.destination("left half on secondary", window: initial, displays: threeDisplays) == nil)
        #expect(WindowDisplay.resolveSelector("secondary", window: initial, displays: threeDisplays) ==
                .ambiguous("Multiple secondary displays exist; specify an explicit display."))

        // Single monitor: secondary and middle both unavailable -> nil (never substitutes primary!)
        #expect(WindowDisplay.destination("maximize on secondary", window: initial, displays: [middleNotchedPrimary]) == nil)
        #expect(WindowDisplay.destination("maximize on middle monitor", window: initial, displays: [middleNotchedPrimary]) == nil)

        // 2D L-shaped 3-display arrangement makes "middle monitor" ambiguous -> nil
        let stackedAboveMiddle = WindowDisplay(
            cocoaBounds: CGRect(x: 0, y: 982, width: 1512, height: 900),
            visible: CGRect(x: 0, y: 982, width: 1512, height: 875),
            primaryTop: primaryTop,
            id: 14,
            scale: 1.0,
            isPrimary: false
        )
        let lShape = [middleNotchedPrimary, rightExternal, stackedAboveMiddle]
        #expect(WindowDisplay.destination("center on middle monitor", window: initial, displays: lShape) == nil)

        // Fullscreen Space and Space ID mismatch block placement without fallback
        let fullScreenMiddle = WindowDisplay(
            cocoaBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visible: CGRect(x: 0, y: 64, width: 1512, height: 894),
            primaryTop: primaryTop,
            id: 12,
            scale: 2.0,
            isPrimary: true,
            notchTopInset: 38,
            activeSpace: DisplaySpaceContext(spaceID: 102, isFullScreenSpace: true)
        )
        #expect(WindowDisplay.resolveDestination(
            "left half on middle monitor",
            window: initial,
            displays: [leftDisplay, fullScreenMiddle, rightExternal]
        ) == nil)
        #expect(WindowDisplay.resolveDestination(
            "left half on middle monitor",
            window: initial,
            displays: threeDisplays,
            requiredSpaceID: 999
        ) == nil)

        // Window off all displays with no explicit monitor fails closed
        let offscreen = CGRect(x: 9000, y: 9000, width: 400, height: 300)
        #expect(WindowDisplay.destination("left half", window: offscreen, displays: threeDisplays) == nil)
    }

    @Test func independentPostMoveVerificationHandlesToleranceMinimumSizeNotchAndWrongDisplay() throws {
        let displays = [leftDisplay, middleNotchedPrimary, rightExternal]
        let original = CGRect(x: -1800, y: 60, width: 900, height: 700)
        let target = try #require(
            WindowDisplay.resolveDestination("left half on middle monitor", window: original, displays: displays)
        )

        let plan = WindowPlacement.resizeMovePlan(from: original, to: target.frame)
        #expect(plan == [
            .resize(CGSize(width: 756, height: 700)),
            .move(CGPoint(x: 0, y: 38)),
            .resize(CGSize(width: 756, height: 880)),
            .move(CGPoint(x: 0, y: 38))
        ])

        let tol = FrameVerificationTolerance.forDisplay(scale: target.display.scale)
        // Within 2pt tolerance -> verified
        let slightlyRounded = CGRect(x: 1, y: 39, width: 755, height: 879)
        let okOutcome = WindowPlacement.verifyMove(
            requested: target.frame,
            actual: slightlyRounded,
            original: original,
            targetDisplay: target.display,
            displays: displays,
            tolerance: tol
        )
        #expect(okOutcome.isVerified)

        // Outside tolerance due to app minimum width 850pt -> partial (safe inverse)
        let minWidthActual = CGRect(x: 0, y: 38, width: 850, height: 880)
        let partialOutcome = WindowPlacement.verifyMove(
            requested: target.frame,
            actual: minWidthActual,
            original: original,
            targetDisplay: target.display,
            displays: displays,
            minimumSize: CGSize(width: 850, height: 400),
            tolerance: tol
        )
        #expect(partialOutcome.isPartial)

        // Overlaps notch / menu bar -> mismatch
        let underNotch = CGRect(x: 0, y: 12, width: 756, height: 880)
        let notchOutcome = WindowPlacement.verifyMove(
            requested: target.frame,
            actual: underNotch,
            original: original,
            targetDisplay: target.display,
            displays: displays,
            tolerance: tol
        )
        #expect(!notchOutcome.isVerified && !notchOutcome.isPartial)

        // Landed on wrong display -> mismatch
        let wrongDisplay = CGRect(x: 1600, y: 50, width: 756, height: 880)
        let wrongOutcome = WindowPlacement.verifyMove(
            requested: target.frame,
            actual: wrongDisplay,
            original: original,
            targetDisplay: target.display,
            displays: displays,
            tolerance: tol
        )
        #expect(!wrongOutcome.isVerified && !wrongOutcome.isPartial)

        // Unchanged at original -> mismatch
        let unchanged = WindowPlacement.verifyMove(
            requested: target.frame,
            actual: original,
            original: original,
            targetDisplay: target.display,
            displays: displays,
            tolerance: tol
        )
        #expect(!unchanged.isVerified && !unchanged.isPartial)
    }
}
