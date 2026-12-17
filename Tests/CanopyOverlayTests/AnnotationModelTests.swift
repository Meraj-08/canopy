import CoreGraphics
import Testing
@testable import CanopyOverlay

struct AnnotationModelTests {
    @Test func secureFieldBlocksOverlayAnnotation() {
        var store = AnnotationStore()
        let pwFrame = CGRect(x: 100, y: 100, width: 200, height: 32)
        let box = ScreenAnnotation(id: "b1", kind: .box, rect: CGRect(x: 110, y: 105, width: 100, height: 20))
        if case .failure(.secureFieldBlocked) = store.add(box, secureFieldFrames: [pwFrame]) {
            // expected
        } else {
            Issue.record("Annotation overlapping a secure field must be blocked")
        }
        #expect(store.items.isEmpty)
    }

    @Test func keptLimitAndAutoFadeExpiry() {
        var store = AnnotationStore(maxTotal: 10, maxKept: 2, defaultFadeSeconds: 6.0)
        if case .failure = store.add(ScreenAnnotation(id: "k1", kind: .circle, rect: CGRect(x: 0, y: 0, width: 20, height: 20), keep: true, createdAt: 10)) {
            Issue.record("k1 should succeed")
        }
        if case .failure = store.add(ScreenAnnotation(id: "k2", kind: .circle, rect: CGRect(x: 30, y: 0, width: 20, height: 20), keep: true, createdAt: 10)) {
            Issue.record("k2 should succeed")
        }
        if case .failure(.keptLimitReached) = store.add(ScreenAnnotation(id: "k3", kind: .circle, rect: CGRect(x: 60, y: 0, width: 20, height: 20), keep: true, createdAt: 10)) {
            // expected
        } else {
            Issue.record("k3 must fail with keptLimitReached")
        }
        if case .failure = store.add(ScreenAnnotation(id: "e1", kind: .step, rect: CGRect(x: 90, y: 0, width: 20, height: 20), stepNumber: 1, keep: false, createdAt: 10)) {
            Issue.record("e1 should succeed")
        }
        store.pruneExpired(now: 17.0)
        #expect(store.items.count == 2)
    }
}
