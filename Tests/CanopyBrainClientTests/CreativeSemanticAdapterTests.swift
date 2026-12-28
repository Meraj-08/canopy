import Testing
@testable import CanopyBrainClient

@Suite("Synthetic creative selection advice")
struct CreativeSemanticAdapterTests {
    private typealias Adapter = CreativeSemanticAdapter
    private let stroke = Adapter.BoardItem(id: 1, kind: .stroke)
    private let connector = Adapter.BoardItem(id: 2, kind: .connector)
    private let slide = Adapter.Slide(id: 3, layout: .content, shapeIDs: [1, 2])
    private let other = Adapter.Slide(id: 4, layout: .content, shapeIDs: [1])
    private let shape = Adapter.Target.shape(slideID: 3, layout: .content, shapeID: 1)

    private func snapshot(
        _ contents: Adapter.Contents, document: UInt = 10, revision: UInt = 2,
        selection: [Adapter.Target]? = nil
    ) -> Adapter.Snapshot {
        .init(documentID: document, revision: revision, contents: contents, selection: selection)
    }

    @Test func boardKindsAndIdentity() {
        let board = snapshot(.freeform([stroke, connector, .init(id: 3, kind: .stroke)]))
        #expect(Adapter.assess(.selectBoardItem(.stroke), in: board) == .clarify(.boardItem))
        #expect(Adapter.assess(.selectBoardItem(.object), in: board) == .reobserve(.boardItem))
        #expect(Adapter.assess(.selectBoardItem(.stroke, id: 2), in: board) == .reobserve(.boardItem))
        let collision = snapshot(.freeform([stroke, .init(id: 1, kind: .object)]))
        #expect(Adapter.assess(.selectBoardItem(.stroke, id: 1), in: collision) == .clarify(.boardItem))
        guard case .expectation(let expected) = Adapter.assess(.selectBoardItem(.connector), in: board) else {
            Issue.record("Expected a unique connector")
            return
        }
        #expect(expected.target == .boardItem(connector))
        let after = snapshot(.freeform([connector, stroke]), revision: 3, selection: [.boardItem(connector)])
        #expect(expected.verify(after) == .selectionMatches)
        let changed = snapshot(.freeform([stroke]), revision: 3, selection: [.boardItem(connector)])
        #expect(expected.verify(changed) == .stopAndReview)
    }

    @Test func scopeSlideBeforeShape() {
        let deck = snapshot(.keynote([slide, other]))
        #expect(Adapter.assess(.selectSlide(.content), in: deck) == .clarify(.slide))
        #expect(Adapter.assess(.selectShape(on: .content, shapeID: 2), in: deck) == .clarify(.slide))
        #expect(Adapter.assess(.selectSlide(.blank), in: deck) == .reobserve(.slide))
        #expect(Adapter.assess(.selectShape(on: .content, slideID: 3), in: deck) == .clarify(.shape))
        #expect(Adapter.assess(.selectShape(on: .content, slideID: 4, shapeID: 2), in: deck) == .reobserve(.shape))
        let collision = snapshot(.keynote([slide, .init(id: 3, layout: .blank, shapeIDs: [])]))
        #expect(Adapter.assess(.selectSlide(.content, id: 3), in: collision) == .clarify(.slide))
        let duplicates = snapshot(.keynote([.init(id: 3, layout: .title, shapeIDs: [1, 1])]))
        #expect(Adapter.assess(.selectShape(on: .title, shapeID: 1), in: duplicates) == .clarify(.shape))
    }

    @Test func slideIdentitySurvivesReorderingButRequiresLayout() {
        let deck = snapshot(.keynote([slide, other]))
        guard case .expectation(let expected) = Adapter.assess(.selectSlide(.content, id: 4), in: deck) else {
            Issue.record("Expected a unique slide")
            return
        }
        let selection: [Adapter.Target] = [.slide(id: 4, layout: .content)]
        let after = snapshot(.keynote([other, slide]), revision: 3, selection: selection)
        #expect(expected.verify(after) == .selectionMatches)
        let changed = Adapter.Slide(id: 4, layout: .blank, shapeIDs: [1])
        let drift = snapshot(.keynote([changed, slide]), revision: 3, selection: selection)
        #expect(expected.verify(drift) == .stopAndReview)
    }

    @Test func requireFreshExactShapeEvidence() {
        let deck = Adapter.Contents.keynote([slide, other])
        let request = Adapter.Request.selectShape(on: .content, slideID: 3, shapeID: 1)
        guard case .expectation(let expected) = Adapter.assess(request, in: snapshot(deck)) else {
            Issue.record("Expected a unique shape within slide 3")
            return
        }
        #expect(expected.target == shape)
        #expect(expected.verify(snapshot(deck, revision: 3, selection: [shape])) == .selectionMatches)
        #expect(expected.verify(snapshot(deck, selection: [shape])) == .reobserveWithoutRetry)
        #expect(expected.verify(snapshot(deck, revision: 1, selection: [shape])) == .reobserveWithoutRetry)
        #expect(expected.verify(snapshot(deck, revision: 3)) == .reobserveWithoutRetry)
        let wrong = Adapter.Target.shape(slideID: 4, layout: .content, shapeID: 1)
        for selection in [[], [wrong], [wrong, shape]] {
            #expect(expected.verify(snapshot(deck, revision: 3, selection: selection)) == .stopAndReview)
        }
        let switched = snapshot(deck, document: 11, revision: 3, selection: [shape])
        #expect(expected.verify(switched) == .stopAndReview)
        #expect(expected.verify(snapshot(.freeform([stroke]), revision: 3, selection: [shape])) == .stopAndReview)
    }

    @Test func noCrossApplicationFallbackOrNativeEdits() {
        let board = snapshot(.freeform([stroke]))
        let deck = snapshot(.keynote([slide]))
        #expect(Adapter.assess(.selectSlide(.content), in: board) == .unsupported)
        #expect(Adapter.assess(.selectBoardItem(.stroke), in: deck) == .unsupported)
        #expect(Adapter.assess(.createSlide, in: deck) == .unsupported)
        #expect(Adapter.assess(.deleteObject, in: board) == .unsupported)
        #expect(NativeCapabilityRegistry.descriptor(for: "keynote.create_slide") == nil)
        #expect(NativeCapabilityRegistry.descriptor(for: "freeform.select_object") == nil)
    }
}
