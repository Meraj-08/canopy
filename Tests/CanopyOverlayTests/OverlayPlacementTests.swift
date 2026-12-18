import CoreGraphics
import Testing
@testable import CanopyOverlay

struct OverlayPlacementTests {
    private let primary = OverlayDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 60, width: 1440, height: 816), safeTop: 0)
    private let external = OverlayDisplay(id: 2, frame: CGRect(x: -1280, y: 300, width: 1280, height: 800),
        visibleFrame: CGRect(x: -1280, y: 300, width: 1280, height: 775), safeTop: 37)

    @Test func followsIdentityThroughReorderingResizeAndInsetOnlyChange() {
        var placement = OverlayPlacement.waiting(2).refreshed(on: [primary, external])
        #expect(placement == .visible(external))
        #expect(external.topInset == 37)
        let resized = OverlayDisplay(id: 2, frame: primary.frame, visibleFrame: primary.visibleFrame, safeTop: 0)
        placement = placement.refreshed(on: [resized, primary])
        #expect(placement == .visible(resized))
        #expect(resized.topInset == 24)
        let full = OverlayDisplay(id: 2, frame: resized.frame, visibleFrame: resized.frame, safeTop: 0)
        placement = placement.refreshed(on: [full])
        #expect(placement == .visible(full))
        #expect(full.topInset == 0)
    }

    @Test func removalFallsBackAndDoesNotJumpBackOnReconnect() {
        let fallback = OverlayPlacement.visible(external).refreshed(on: [primary])
        #expect(fallback == .visible(primary))
        #expect(fallback.refreshed(on: [external, primary]) == fallback)
        #expect(OverlayPlacement.waiting(nil).refreshed(on: [primary, external]) == fallback)
    }

    @Test func transientOutagePreservesRequestButNeverReopensHiddenOverlay() {
        let waiting = OverlayPlacement.visible(external).refreshed(on: [])
        #expect(waiting == .waiting(2))
        #expect(waiting.refreshed(on: [primary, external]) == .visible(external))
        #expect(OverlayPlacement.hidden.refreshed(on: [primary]) == .hidden)
    }
}
