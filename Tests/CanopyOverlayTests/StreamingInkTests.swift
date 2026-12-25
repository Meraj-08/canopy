import CoreGraphics
import Foundation
import Testing
@testable import CanopyOverlay

@MainActor
struct StreamingInkTests {
    private let strokes = [[CGPoint(x: 0, y: 0), CGPoint(x: 90, y: 0)], [CGPoint(x: 0, y: 50), CGPoint(x: 90, y: 50)]]

    @Test func inkRevealsInPenOrderAndFinishesWithinItsLimit() {
        let duration = InkReveal.duration(strokes)
        #expect(abs(duration - 0.2) < 0.0001)
        #expect(InkReveal.visible(strokes, elapsed: 0).isEmpty)
        let part = InkReveal.visible(strokes, elapsed: duration * 0.75)
        #expect(part.count == 2 && part[0] == strokes[0])
        #expect(abs(part[1][1].x - 45) < 0.001)
        #expect(InkReveal.visible(strokes, elapsed: duration) == strokes)
        #expect(InkReveal.duration([[.zero, CGPoint(x: 1_000_000, y: 0)]]) == InkReveal.maxDuration)
    }

    @Test func stopDuringInkClearsItAndSameIDMovesIt() {
        var store = AnnotationStore()
        let revision = UUID()
        store.beginSession(revision: revision)
        func ink(_ strokes: [[CGPoint]]) -> ScreenAnnotation {
            ScreenAnnotation(id: "@a", kind: .pen, rect: CGRect(x: 0, y: 0, width: 90, height: 50),
                             label: "Hi", targetRevision: revision, strokes: strokes)
        }
        store.add(ink(strokes))
        store.add(ink([strokes[1]]))
        #expect(store.items.count == 1 && store.items[0].strokes == [strokes[1]])
        #expect(store.items[0].accessibilityLabel == "Handwritten note: Hi")
        store.stopOrTakeover(reason: .humanTakeover)
        #expect(store.items.isEmpty)
        if case .success = store.add(ink(strokes)) { Issue.record("Late ink must not appear after takeover.") }
    }

    @Test func handwritingStaysInsideTheTargetWindow() throws {
        let state = OverlayRenderState()
        let display = OverlayDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                                     visibleFrame: CGRect(x: 0, y: 0, width: 1000, height: 776), safeTop: 24, scale: 2)
        let window = CGRect(x: 100, y: 100, width: 500, height: 400)
        state.refresh(on: [display], primaryTop: 800, axWindow: window, identity: UUID(), now: .now, show: true, fallback: 1,
                      invalidateGuidance: {})
        let revision = try #require(state.beginGuidance(now: .now))
        for element in [
            CGRect(x: 120, y: 120, width: 80, height: 24), CGRect(x: 510, y: 470, width: 80, height: 24), window,
        ] {
            let area = try #require(state.inkTextArea(beside: element, characters: 30, revision: revision, now: .now))
            #expect(window.contains(area))
            if element != window { #expect(!area.intersects(element)) }
        }
        #expect(state.inkTextArea(beside: window, characters: 5, revision: UUID(), now: .now) == nil)
        state.stopOrTakeover()
        #expect(state.inkTextArea(beside: window, characters: 5, revision: revision, now: .now) == nil)
    }
}
