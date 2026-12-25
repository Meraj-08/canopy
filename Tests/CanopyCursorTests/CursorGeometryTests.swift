import Testing
import Foundation
import CoreGraphics
@testable import CanopyCursor

struct CursorGeometryTests {
    let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)

    @Test func testStationaryPathAndExactArrival() {
        let start = CursorPlacement(frame: CGRect(x: 100, y: 200, width: 100, height: 100),
                                    tip: CGPoint(x: 50, y: 40))
        let destination = CursorPlacement(frame: start.frame, tip: CGPoint(x: 0.1, y: 0.2))
        for progress: CGFloat in [0, 0.5, 1] {
            #expect(start.interpolated(to: start, progress: progress) == start)
            #expect(start.interpolated(to: destination, progress: progress).frame == start.frame)
        }
        #expect(start.interpolated(to: destination, progress: 1) == destination)
    }

    @Test func testInterpolationAcrossExtremeFiniteCoordinates() {
        let limit = CGFloat.greatestFiniteMagnitude
        let start = CursorPlacement(frame: CGRect(x: -limit, y: limit, width: 100, height: 100),
                                    tip: CGPoint(x: 10, y: 20))
        let destination = CursorPlacement(frame: CGRect(x: limit, y: -limit, width: 100, height: 100),
                                          tip: CGPoint(x: 30, y: 40))
        #expect(start.interpolated(to: destination, progress: 0) == start)
        #expect(start.interpolated(to: destination, progress: 1) == destination)
        for progress: CGFloat in [0.25, 0.5, 0.75] {
            let sample = start.interpolated(to: destination, progress: progress)
            #expect(sample.frame.origin.x.isFinite)
            #expect(sample.frame.origin.y.isFinite)
        }
        let midpoint = start.interpolated(to: destination, progress: 0.5)
        #expect(midpoint.frame.origin == .zero)
        #expect(midpoint.tip == CGPoint(x: 20, y: 30))
    }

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

    @Test func testAgentCursorStatesHaveDistinctBadges() {
        #expect(!AgentCursorState.hidden.isActive)
        #expect(AgentCursorState.hidden.badgeText == nil)
        #expect(AgentCursorState.moving.isActive)
        #expect(AgentCursorState.moving.badgeText == nil)
        let badges: [AgentCursorState: String] = [
            .click: "Click",
            .drag: "Drag",
            .scroll: "Scroll",
            .type: "Type"
        ]
        #expect(Set(badges.values).count == 4)
        for (state, expected) in badges {
            #expect(state.isActive)
            #expect(state.badgeText == expected)
        }
    }

    @Test func testLifecycleTracksCoordinatesAndDismissesImmediately() throws {
        var lifecycle = AgentCursorLifecycle()
        #expect(!lifecycle.isVisible)
        #expect(lifecycle.state == .hidden)

        for (action, point) in [
            (AgentCursorState.click, CGPoint(x: 200, y: 150)),
            (.drag, CGPoint(x: 420, y: 310)),
            (.scroll, CGPoint(x: 640, y: 400)),
            (.type, CGPoint(x: 800, y: 220))
        ] {
            let before = lifecycle.generation
            let shown = lifecycle.show(
                axPoint: point,
                screens: [primary],
                action: action,
                modeIsDrive: true,
                label: action.rawValue
            )
            #expect(shown)
            #expect(lifecycle.isVisible)
            #expect(lifecycle.state == action)
            #expect(lifecycle.label == action.rawValue)
            #expect(lifecycle.lastDismissReason == nil)
            #expect(lifecycle.generation > before)
            let placement = try #require(lifecycle.placement)
            #expect(placement.frame.minX + placement.tip.x == point.x)
            #expect(placement.frame.minY + placement.tip.y == primary.maxY - point.y)
        }

        for reason in [
            AgentCursorLifecycle.DismissReason.stopped,
            .doubleEscape,
            .takeover,
            .screenChanged
        ] {
            let reshown = lifecycle.show(
                axPoint: CGPoint(x: 300, y: 300),
                screens: [primary],
                action: .click,
                modeIsDrive: true,
                label: "click"
            )
            #expect(reshown)
            let before = lifecycle.generation
            lifecycle.dismiss(reason)
            #expect(!lifecycle.isVisible)
            #expect(lifecycle.state == .hidden)
            #expect(lifecycle.placement == nil)
            #expect(lifecycle.label == nil)
            #expect(lifecycle.lastDismissReason == reason)
            #expect(lifecycle.generation > before)
        }
    }

    @Test func testGuideModeAndVisibilityPreferenceBlockCursor() {
        var lifecycle = AgentCursorLifecycle(isEnabled: true)
        let guideShown = lifecycle.show(
            axPoint: CGPoint(x: 250, y: 250),
            screens: [primary],
            action: .click,
            modeIsDrive: false,
            label: "click"
        )
        #expect(!guideShown)
        #expect(!lifecycle.isVisible)
        #expect(lifecycle.lastDismissReason == .guideMode)

        let dragShown = lifecycle.show(
            axPoint: CGPoint(x: 250, y: 250),
            screens: [primary],
            action: .drag,
            modeIsDrive: true,
            label: "drag"
        )
        #expect(dragShown)
        #expect(lifecycle.isVisible)

        lifecycle.setEnabled(false)
        #expect(!lifecycle.isVisible)
        #expect(lifecycle.lastDismissReason == .disabled)
        let disabledShown = lifecycle.show(
            axPoint: CGPoint(x: 250, y: 250),
            screens: [primary],
            action: .click,
            modeIsDrive: true,
            label: "click"
        )
        #expect(!disabledShown)
        #expect(lifecycle.lastDismissReason == .disabled)

        lifecycle.setEnabled(true)
        let scrollShown = lifecycle.show(
            axPoint: CGPoint(x: 250, y: 250),
            screens: [primary],
            action: .scroll,
            modeIsDrive: true,
            label: "scroll"
        )
        #expect(scrollShown)
        #expect(lifecycle.isVisible)
    }

    @Test @MainActor func testCursorOverlayIsClickThroughAndNonActivating() {
        let overlay = CursorOverlay()
        #expect(overlay.isClickThroughAndNonActivating)
        #expect(!overlay.isVisible)
        overlay.dismiss(.takeover)
        #expect(overlay.lifecycle.lastDismissReason == .takeover)
        #expect(overlay.currentState == .hidden)
    }
}
