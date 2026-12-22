import Foundation
import Testing
@testable import CanopyOverlay

struct GuidePipPlacementTests {
    @Test func choosesAVisibleSideWithoutCoveringTheTarget() throws {
        let visible = CGRect(x: 16, y: 36, width: 760, height: 510)
        let target = CGRect(x: 691, y: 230, width: 84, height: 30)
        let placement = try #require(GuidePipPlacement.next(to: target, in: visible))
        #expect(placement.side == .left)
        #expect(visible.contains(placement.body))
        #expect(!placement.body.intersects(target))
        #expect(!target.contains(placement.pointerEnd))
    }

    @Test func leavesTheControlUnobscuredWhenNoSideFits() {
        let visible = CGRect(x: 0, y: 0, width: 115, height: 115)
        let target = CGRect(x: 10, y: 10, width: 95, height: 95)
        #expect(GuidePipPlacement.next(to: target, in: visible) == nil)
        #expect(GuidePipPlacement.next(to: .infinite, in: visible) == nil)
    }
}

@MainActor
struct GuidePipLifetimeTests {
    @Test func negativeOriginAndDisplayMoveInvalidateTheOldCue() throws {
        let started = ContinuousClock.now
        defer { print("G01 move", started.duration(to: .now)) }
        let state = OverlayRenderState()
        let identity = UUID()
        let primary = CGRect(x: 0, y: 0, width: 800, height: 600)
        let secondary = CGRect(x: -800, y: 80, width: 800, height: 600)
        let screens = [
            OverlayDisplay(id: 1, frame: primary, visibleFrame: primary, safeTop: 0),
            OverlayDisplay(id: 2, frame: secondary, visibleFrame: secondary, safeTop: 0, scale: 2)
        ]
        let window = CGRect(x: -720, y: 0, width: 600, height: 400)
        let target = CGRect(x: -470, y: 130, width: 48, height: 28)
        let now = ContinuousClock.now
        state.refresh(on: screens, primaryTop: 600, axWindow: window, identity: identity, now: now,
                      show: true, invalidateGuidance: {})
        let revision = try #require(state.beginGuidance(now: now))
        #expect(state.showGuidePip(nearAXFrame: target, revision: revision, phase: .waitingForClick, now: now))
        #expect(state.guidePip?.target == CGRect(x: 330, y: 210, width: 48, height: 28))
        state.refresh(on: screens, primaryTop: 600, axWindow: window.offsetBy(dx: 800, dy: 0),
                      identity: identity, now: now, invalidateGuidance: {})
        #expect(state.guidePip == nil)
        #expect(!state.showGuidePip(nearAXFrame: target.offsetBy(dx: 800, dy: 0), revision: revision,
                                    phase: .waitingForClick, now: now))
    }

    @Test func rejectsStaleRevisionsAndTracksFreshTargetEvidence() throws {
        let state = OverlayRenderState()
        let identity = UUID()
        let frame = CGRect(x: 20, y: 40, width: 700, height: 490)
        let quickActions = CGRect(x: 580, y: 185, width: 120, height: 24)
        let removeBackground = CGRect(x: 520, y: 295, width: 180, height: 32)
        let t = ContinuousClock.now
        refresh(state, window: frame, identity: identity, now: t, show: true)

        let initial = try #require(state.beginGuidance(now: t))
        #expect(state.showGuidePip(nearAXFrame: quickActions, revision: initial, phase: .waitingForClick, now: t))
        let previous = try #require(state.guidePip)
        #expect(previous.phase.caption == "Click here")

        let next = try #require(state.beginGuidance(now: t + .seconds(1)))
        #expect(state.guidePip == nil)
        #expect(!state.showGuidePip(nearAXFrame: quickActions, revision: initial, phase: .waitingForClick, now: t))
        #expect(state.showGuidePip(nearAXFrame: removeBackground, revision: next, phase: .waitingForClick, now: t + .seconds(1)))
        #expect(state.guidePip?.target != previous.target)
        refresh(state, window: frame, identity: UUID(), now: t + .seconds(2))
        #expect(state.guidePip == nil)
        #expect(!state.showGuidePip(nearAXFrame: removeBackground, revision: next, phase: .waitingForClick, now: t + .seconds(2)))
    }

    @Test func verifiedCueIsBriefAndStopClearsTheWaitingCue() throws {
        let state = OverlayRenderState()
        let identity = UUID()
        let frame = CGRect(x: 100, y: 80, width: 500, height: 420)
        let anchor = CGRect(x: 410, y: 210, width: 140, height: 24)
        let t = ContinuousClock.now
        refresh(state, window: frame, identity: identity, now: t, show: true)
        let revision = try #require(state.beginGuidance(now: t))
        #expect(state.showGuidePip(nearAXFrame: anchor, revision: revision, phase: .verified, now: t))
        #expect(state.guidePip?.phase.caption == "Verified")
        refresh(state, window: frame, identity: identity, now: t + .seconds(2))
        #expect(state.guidePip == nil)

        let next = try #require(state.beginGuidance(now: t + .seconds(3)))
        #expect(state.showGuidePip(nearAXFrame: anchor, revision: next, phase: .waitingForClick, now: t + .seconds(3)))
        state.stopOrTakeover()
        #expect(state.guidePip == nil)
        #expect(!state.showGuidePip(nearAXFrame: anchor, revision: next, phase: .waitingForClick, now: t + .seconds(3)))
    }

    private func refresh(_ state: OverlayRenderState, window: CGRect, identity: UUID,
                         now: ContinuousClock.Instant, show: Bool = false) {
        let frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        let visible = CGRect(x: 0, y: 24, width: 800, height: 550)
        let screen = OverlayDisplay(id: 1, frame: frame, visibleFrame: visible, safeTop: 26, scale: 2)
        state.refresh(on: [screen], primaryTop: frame.maxY, axWindow: window,
                      identity: identity, now: now, show: show, invalidateGuidance: {})
    }
}
