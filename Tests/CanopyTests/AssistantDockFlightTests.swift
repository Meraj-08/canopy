import AppKit
import Testing
@testable import Canopy

@MainActor
struct AssistantDockFlightTests {
    private let primary = CGRect(x: 0, y: 0, width: 1_440, height: 900)
    private let left = CGRect(x: -1_280, y: 100, width: 1_280, height: 800)

    private func layout(_ edge: AssistantDockTarget.Edge, autoHide: Bool = false) -> AssistantDockTarget.Layout {
        let primaryVisible = autoHide || edge != .bottom
            ? primary : CGRect(x: 0, y: 64, width: 1_440, height: 836)
        let leftVisible = edge != .left
            ? left : CGRect(x: -1_216, y: 100, width: 1_216, height: 800)
        return .init(screens: [.init(frame: primary, visible: primaryVisible), .init(frame: left, visible: leftVisible)],
                     edge: edge, autoHide: autoHide, tileSize: 48, dockRevision: nil, dockPID: nil)
    }

    @Test func convertsExactTileOnASecondaryScreenAndRejectsOffscreenGeometry() {
        let layout = layout(.left)
        let tile = CGRect(x: -1_270, y: 206, width: 44, height: 44)
        #expect(layout.appKitCenter(of: tile) == CGPoint(x: -1_248, y: 672))
        #expect(layout.appKitCenter(of: CGRect(x: -2_000, y: 206, width: 44, height: 44)) == nil)
        #expect(layout.appKitCenter(of: .zero) == nil)
    }

    @Test func boundedReopenHintsAndFallbackUseDockEdgeRatherThanHUDDisplay() {
        let hud = CGPoint(x: -640, y: 850)
        let bottom = layout(.bottom)
        #expect(bottom.fallback(near: hud) == CGPoint(x: 720, y: 32))
        #expect(bottom.containsDockPoint(CGPoint(x: 366, y: 23), near: hud))
        #expect(!bottom.containsDockPoint(CGPoint(x: 366, y: 150), near: hud))
        let left = layout(.left)
        #expect(left.fallback(near: CGPoint(x: 700, y: 880)) == CGPoint(x: -1_248, y: 500))
        #expect(left.containsDockPoint(CGPoint(x: -1_247, y: 620), near: hud))
        let right = layout(.right, autoHide: true)
        let rightHint = CGPoint(x: 1_410, y: 360)
        #expect(right.fallback(near: hud) == CGPoint(x: 1_412, y: 450))
        #expect(right.containsDockPoint(rightHint, near: hud))
        let hiddenBottom = layout(.bottom, autoHide: true)
        #expect(hiddenBottom.fallback(near: hud) == CGPoint(x: -640, y: 128))
    }

    @Test func movesBothAxesAndShrinksAllTheWayToTheTile() {
        let rest = AssistantDockFlight.Pose(center: CGPoint(x: 720, y: 867), scale: 1)
        let tile = AssistantDockFlight.Pose(center: CGPoint(x: 382, y: 25), scale: 0.22)
        let flight = AssistantDockFlight(start: rest, end: tile, revealing: false)
        let mid = flight.pose(at: flight.duration / 2)
        #expect(mid.center.x < rest.center.x && mid.center.x > tile.center.x)
        #expect(mid.center.y < rest.center.y && mid.center.y > tile.center.y)
        #expect(mid.scale < 1 && mid.scale > 0)
        #expect(flight.duration >= 0.2 && flight.duration <= 0.38)
        let end = flight.pose(at: flight.duration)
        #expect(abs(end.scale - 0.22) < 0.001)
        #expect(end.frame.midX == tile.center.x && end.frame.midY == tile.center.y)
        #expect(tile.frame.minY < 0) // The surrogate can straddle a physical screen edge.
        let reverse = AssistantDockFlight(start: mid, end: rest, revealing: true)
        #expect(reverse.pose(at: 0) == mid)
        #expect(reverse.pose(at: reverse.duration) == rest)
    }

    @Test func reducedMotionAndCancellationDoNotPlayOldFrames() async {
        let start = AssistantDockFlight.Pose(center: .zero, scale: 1)
        let end = AssistantDockFlight.Pose(center: CGPoint(x: 200, y: 800), scale: 0.22)
        let flight = AssistantDockFlight(start: start, end: end, revealing: false)
        var reducedFrames = 0
        let skipped = await flight.play(reduceMotion: { true }) { _ in reducedFrames += 1 }
        #expect(skipped && reducedFrames == 0)
        let result = await Task {
            var frames: [AssistantDockFlight.Pose] = []
            let finished = await flight.play(reduceMotion: { false }) {
                frames.append($0)
                withUnsafeCurrentTask { $0?.cancel() }
            }
            return (finished, frames)
        }.value
        #expect(!result.0 && result.1.count == 1 && result.1.last != end)
    }
}
