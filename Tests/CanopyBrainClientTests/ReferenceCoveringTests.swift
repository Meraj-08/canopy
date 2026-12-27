import ApplicationServices
import CoreGraphics
import os
import Testing
@testable import CanopyBrainClient

@Suite("A covered or stale control is not used")
struct ReferenceCoveringTests {
    private let window = CGRect(x: 0, y: 0, width: 800, height: 600)
    private let button = CGRect(x: 40, y: 80, width: 120, height: 32)

    private func refusal(
        drive: Bool = true,
        kind: String = "ax_press",
        role: String = kAXButtonRole as String,
        frame: CGRect? = nil,
        boundsChanged: Bool = false,
        covered: Bool = true
    ) -> String? {
        ReferenceCovering.refusal(
            drive: drive,
            kind: kind,
            role: role,
            frame: frame ?? button,
            windowFrame: window,
            boundsChanged: boundsChanged,
            midpointCovered: covered
        )
    }

    @Test func coveredUnmovedControlIsRefusedAndReread() {
        let message = refusal()
        #expect(message == TargetRefusal.covered.message)
        let result = DesktopResult.refused(message ?? "", refresh: true)
        #expect(result.canLookAgain)
        #expect(result.dispatchCertainty == .notSent)
    }

    @Test func uncoveredUnmovedControlCanStillBeUsed() {
        #expect(refusal(covered: false) == nil)
        #expect(refusal(kind: "click", covered: false) == nil)
        #expect(refusal(kind: "type", role: kAXTextAreaRole as String, covered: false) == nil)
    }

    @Test func menuItemsAreNotHitTargets() {
        // The menu route finds an item by name and presses it in the menu.
        // The system hit-test returns the menu or the bar, not the item.
        #expect(refusal(kind: "ax_press", role: kAXMenuItemRole as String) == nil)
        #expect(refusal(kind: "press", role: kAXMenuBarItemRole as String) == nil)
    }

    @Test func rowsAreSelectedByName() {
        // A row is selected by its name. The hit target is a cell inside the row.
        #expect(refusal(kind: "select", role: kAXRowRole as String) == nil)
    }

    @Test func offscreenScrollTargetsStayReachable() {
        // The midpoint is outside the window, so a hit would land on another window.
        let below = CGRect(x: 20, y: 900, width: 200, height: 44)
        #expect(refusal(kind: "scroll", role: kAXGroupRole as String, frame: below) == nil)
        let bar = CGRect(x: 770, y: 40, width: 14, height: 500)
        #expect(refusal(kind: "scroll", role: kAXScrollBarRole as String, frame: bar) == TargetRefusal.covered.message)
    }

    @Test func pressTypeAndReviewedClickAreNotCheckedTwice() {
        // visual press and reviewed click already hit-test the point they will use.
        // Type has no later hit-test, so an unmoved covered field is refused here.
        for kind in ["reviewed_click", "reviewed_drag", "visual_click", "lesson_press"] {
            #expect(refusal(kind: kind) == nil, "\(kind)")
        }
        #expect(refusal(kind: "type", role: kAXTextFieldRole as String) == TargetRefusal.covered.message)
        #expect(refusal(kind: "ax_set", role: kAXTextFieldRole as String) == TargetRefusal.covered.message)
        #expect(refusal(kind: "click") == TargetRefusal.covered.message)
    }

    @Test func aMovedControlStaysWithTheExistingMatcher() {
        // resolveMovedControl already hit-tests after the frame changes.
        #expect(refusal(boundsChanged: true) == nil)
    }

    @Test func aReadDoesNotNeedACoveringCheck() {
        #expect(refusal(kind: "inspect") == nil)
        #expect(refusal(kind: "verify") == nil)
        #expect(refusal(drive: false) == nil)
    }
}

@MainActor
@Suite("Pinned window notices only retire a reference")
struct PinnedWindowWatchTests {
    private func watch(ownAction: @escaping @Sendable () -> Bool = { false }) -> PinnedWindowWatch {
        PinnedWindowWatch(pinnedPID: 41, overlayPIDs: [7], ownAction: ownAction)
    }

    @Test func aNoticeBetweenObservationAndActionForcesAReread() {
        let watch = watch()
        watch.rearm()
        watch.endSettlingForTesting()
        #expect(watch.takeStale(ownAction: false) == false)
        watch.note(.moved, sourcePID: 41)
        #expect(watch.takeStale(ownAction: false))
        let refusal = DesktopResult.refused("Observed layout changed", refresh: true)
        #expect(refusal.canLookAgain)
        #expect(refusal.dispatchCertainty == .notSent)
        #expect(watch.takeStale(ownAction: false) == false)
    }

    @Test func ownActionNoticesDoNotLoop() {
        let acting = OSAllocatedUnfairLock(initialState: true)
        let watch = watch { acting.withLock { $0 } }
        watch.endSettlingForTesting()
        for _ in 0..<40 {
            watch.note(.value, sourcePID: 41)
            watch.note(.layout, sourcePID: 41)
            watch.note(.focusedElement, sourcePID: 41)
        }
        #expect(watch.takeStale(ownAction: true) == false)
        #expect(watch.hasPendingStale(ownAction: true) == false)
        acting.withLock { $0 = false }
        #expect(watch.hasPendingStale(ownAction: false))
        #expect(watch.takeStale(ownAction: false))
        #expect(watch.takeStale(ownAction: false) == false)
        #expect(watch.hasPendingStale(ownAction: false) == false)
    }

    @Test func canopyOverlayAndOtherProcessesAreIgnored() {
        let watch = watch()
        watch.endSettlingForTesting()
        watch.note(.resized, sourcePID: 7)
        watch.note(.moved, sourcePID: 99)
        watch.note(.ignored, sourcePID: 41)
        #expect(watch.hasPendingStale(ownAction: false) == false)
        watch.note(.focusedElement, sourcePID: 41)
        #expect(watch.hasPendingStale(ownAction: false))
    }

    @Test func anInstallBurstIsCoalescedAway() {
        let watch = watch()
        watch.rearm()
        watch.note(.layout, sourcePID: 41)
        watch.note(.value, sourcePID: 41)
        #expect(watch.hasPendingStale(ownAction: false) == false)
        watch.endSettlingForTesting()
        watch.note(.layout, sourcePID: 41)
        watch.note(.resized, sourcePID: 41)
        #expect(watch.takeStale(ownAction: false))
        #expect(watch.takeStale(ownAction: false) == false)
    }

    @Test func observersAreRemovedOnceAtTheEnd() {
        let watch = watch()
        var live = 0
        let installed = watch.install {
            live += 1
            return { live -= 1 }
        }
        #expect(installed)
        #expect(live == 1)
        #expect(watch.isInstalled)
        watch.stop()
        #expect(live == 0)
        #expect(watch.isInstalled == false)
        watch.stop()
        #expect(live == 0)
    }
}
