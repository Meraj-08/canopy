import CoreGraphics
import Foundation
import Testing
@testable import CanopyOverlay

struct GuideOverlayPolishTests {
    @Test func calloutAndFieldOutlineFactoriesAndAccessibilityLabels() throws {
        let rev = UUID()
        let callout = ScreenAnnotation.callout(
            id: "c1",
            rect: CGRect(x: 120, y: 180, width: 220, height: 64),
            text: "Enter your recipient email here",
            stepNumber: 2,
            colorName: "cyan",
            targetRevision: rev,
            displayID: 1,
            displayScale: 2.0
        )
        #expect(callout.kind == .callout)
        #expect(callout.kind.rawValue == "callout")
        #expect(callout.isReadOnlyGuideOverlay)
        #expect(callout.accessibilityLabel == "Step 2 note: Enter your recipient email here")

        let outline = ScreenAnnotation.fieldOutline(
            id: "f1",
            rect: CGRect(x: 100, y: 120, width: 280, height: 34),
            label: "To",
            stepNumber: 1,
            colorName: "blue",
            elementRef: 7,
            targetRevision: rev,
            displayID: 1,
            displayScale: 2.0
        )
        #expect(outline.kind == .fieldOutline)
        #expect(outline.kind.rawValue == "field_outline")
        #expect(outline.isReadOnlyGuideOverlay)
        #expect(outline.accessibilityLabel == "Step 1 field: To")

        let stroke = ScreenAnnotation(
            id: "s1",
            kind: .stroke,
            rect: CGRect(x: 40, y: 40, width: 120, height: 40),
            endPoint: CGPoint(x: 160, y: 80),
            label: "Drag here",
            targetRevision: rev
        )
        #expect(stroke.accessibilityLabel == "Guide stroke: Drag here")
    }

    @Test func storeBlocksCalloutAndFieldOutlineOnSecureFieldsAndStaleRevisions() {
        var store = AnnotationStore(maxTotal: 12, maxKept: 4, defaultFadeSeconds: 6.0)
        let activeRev = UUID()
        let staleRev = UUID()
        store.beginSession(revision: activeRev)

        let passwordRect = CGRect(x: 200, y: 200, width: 220, height: 36)
        let calloutOnSecure = ScreenAnnotation.callout(
            id: "c-sec",
            rect: CGRect(x: 210, y: 205, width: 120, height: 40),
            text: "Password field",
            targetRevision: activeRev
        )
        if case .failure(.secureFieldBlocked) = store.add(calloutOnSecure, secureFieldFrames: [passwordRect]) {
            // expected
        } else {
            Issue.record("Callout overlapping a secure field must be blocked")
        }

        let outlineOnSecure = ScreenAnnotation.fieldOutline(
            id: "f-sec",
            rect: CGRect(x: 195, y: 198, width: 230, height: 40),
            label: "Password",
            targetRevision: activeRev
        )
        if case .failure(.secureFieldBlocked) = store.add(outlineOnSecure, secureFieldFrames: [passwordRect]) {
            // expected
        } else {
            Issue.record("Field outline overlapping a secure field must be blocked")
        }

        let staleCallout = ScreenAnnotation.callout(
            id: "c-stale",
            rect: CGRect(x: 10, y: 10, width: 120, height: 40),
            text: "Old step",
            targetRevision: staleRev
        )
        if case .failure(.staleRevision) = store.add(staleCallout) {
            // expected
        } else {
            Issue.record("Stale revision callout must be rejected")
        }

        #expect(store.items.isEmpty)
    }

    @Test func storeExpiryAndStopClearsGuideOverlays() {
        var store = AnnotationStore(maxTotal: 12, maxKept: 4, defaultFadeSeconds: 5.0)
        let rev = UUID()
        store.beginSession(revision: rev)

        let ephemeral = ScreenAnnotation.callout(
            id: "c-eph",
            rect: CGRect(x: 10, y: 10, width: 180, height: 48),
            text: "Click Next",
            keep: false,
            createdAt: 100.0,
            targetRevision: rev
        )
        let keptOutline = ScreenAnnotation.fieldOutline(
            id: "f-keep",
            rect: CGRect(x: 10, y: 80, width: 240, height: 32),
            label: "Subject",
            keep: true,
            createdAt: 100.0,
            targetRevision: rev
        )
        #expect((try? store.add(ephemeral).get()) != nil)
        #expect((try? store.add(keptOutline).get()) != nil)

        store.pruneExpired(now: 106.0)
        #expect(store.items.map(\.id) == ["f-keep"])

        store.stopOrTakeover(reason: .userStopped)
        #expect(store.isEmpty)
        #expect(store.isPaused)
        #expect(store.lastClearReason == .userStopped)

        let afterStop = ScreenAnnotation.callout(
            id: "c-after",
            rect: CGRect(x: 20, y: 20, width: 120, height: 36),
            text: "Blocked"
        )
        if case .failure(.paused) = store.add(afterStop) {
            // expected
        } else {
            Issue.record("Guide overlays must be rejected after Stop")
        }
    }
}
