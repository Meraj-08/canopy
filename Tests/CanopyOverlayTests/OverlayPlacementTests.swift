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

extension OverlayPlacementTests {
    @Test func axCoordinatesUsePrimaryTopAndLargestOverlap() {
        let above = OverlayDisplay(id: 3, frame: CGRect(x: 0, y: 900, width: 1440, height: 800),
            visibleFrame: CGRect(x: 0, y: 900, width: 1440, height: 800), safeTop: 0)
        let below = OverlayDisplay(id: 4, frame: CGRect(x: 0, y: -800, width: 1440, height: 800),
            visibleFrame: CGRect(x: 0, y: -800, width: 1440, height: 800), safeTop: 0)
        func resolve(_ frame: CGRect) -> OverlayDisplay? {
            OverlayPlacement.waiting(primary.id).refreshed(on: [primary, external, above, below],
                axWindow: frame, primaryTop: primary.frame.maxY).display
        }
        #expect(resolve(CGRect(x: -850, y: -100, width: 400, height: 200)) == external)
        #expect(resolve(CGRect(x: 90, y: -550, width: 400, height: 200)) == above)
        #expect(resolve(CGRect(x: 90, y: 950, width: 400, height: 200)) == below)
        #expect(resolve(CGRect(x: -300, y: 100, width: 400, height: 200)) == external)
        #expect(resolve(CGRect(x: -200, y: 100, width: 400, height: 200)) == primary)
        for frame in [CGRect.zero, .null, .infinite, CGRect(x: 4000, y: 0, width: 100, height: 100)] {
            #expect(resolve(frame) == primary)
        }
    }

    @Test @MainActor func repeatedShowKeepsTieAndResizeDropsOldPoints() {
        let state = OverlayRenderState()
        let spanning = CGRect(x: -200, y: 100, width: 400, height: 200)
        var invalidations = 0
        func show(_ display: OverlayDisplay, fallback: CGDirectDisplayID) {
            state.refresh(on: [primary, display], primaryTop: primary.frame.maxY, axWindow: spanning,
                          show: true, fallback: fallback) { invalidations += 1 }
        }
        show(external, fallback: external.id)
        state.annotations = [ScreenAnnotation(kind: .box, rect: spanning)]
        show(external, fallback: primary.id)
        #expect(state.placement == .visible(external))
        #expect(state.annotations.count == 1 && invalidations == 1)
        let frame = CGRect(x: -1600, y: 300, width: 1600, height: 800)
        let resized = OverlayDisplay(id: external.id, frame: frame, visibleFrame: frame, safeTop: 42)
        show(resized, fallback: primary.id)
        #expect(state.placement == .visible(resized))
        #expect(state.topInset == 42)
        #expect(state.annotations.isEmpty && invalidations == 2)
        #expect(state.placement.annotationRect(CGRect(x: 0.5, y: 0, width: 0.25, height: 0.5)) ==
                CGRect(x: 800, y: 0, width: 400, height: 400))
    }

    @Test @MainActor func backgroundTargetAndGeometryChangesInvalidateStoredGuidance() {
        let state = OverlayRenderState()
        var store = AnnotationStore()
        let target = CGRect(x: -900, y: 100, width: 600, height: 300)
        func refresh(_ screens: [OverlayDisplay], _ window: CGRect?, show: Bool = false, changed: Bool = false) {
            state.refresh(on: screens, primaryTop: primary.frame.maxY, axWindow: window,
                          show: show, fallback: primary.id, screensChanged: changed) { store.clearAll() }
        }
        func draw() {
            store.add(ScreenAnnotation(kind: .box, rect: target, keep: true))
            state.annotations = store.items
        }
        refresh([primary, external], target, show: true)
        #expect(state.placement == .visible(external))
        #expect(state.topInset == 37)
        #expect(state.placement.annotationRect(CGRect(x: 0.5, y: 0.25, width: 0.25, height: 0.01)) ==
                CGRect(x: 640, y: 200, width: 320, height: 24))
        draw()
        refresh([primary, external], target, show: true)
        #expect(state.annotations.count == 1 && store.items.count == 1)
        refresh([primary, external], target, changed: true)
        #expect(state.annotations.isEmpty && store.items.isEmpty)
        draw()
        refresh([primary, external], target.offsetBy(dx: 10, dy: 0))
        #expect(state.annotations.isEmpty && store.items.isEmpty)
        draw()
        refresh([primary, external], target.offsetBy(dx: 1000, dy: 0))
        #expect(state.placement == .visible(primary))
        #expect(state.topInset == 24)
        #expect(state.annotations.isEmpty && store.items.isEmpty)
        draw()
        refresh([], nil, changed: true)
        #expect(state.annotations.isEmpty && store.items.isEmpty)
        #expect(state.placement.annotationRect(target) == nil)
        refresh([primary, external], target)
        #expect(state.placement == .visible(external))
        state.placement = .hidden
        refresh([primary, external], target, changed: true)
        #expect(state.placement == .hidden)
    }
}
