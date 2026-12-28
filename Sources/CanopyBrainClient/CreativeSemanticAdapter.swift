/// A synthetic model of selection only. No native capability, action, or wire format.
/// Fixture IDs are stable across observations and unique within their container.
enum CreativeSemanticAdapter {
    enum BoardKind: Sendable { case object, stroke, connector }
    enum Layout: Sendable { case title, content, blank }

    struct BoardItem: Equatable, Sendable {
        let id: UInt
        let kind: BoardKind
    }

    struct Slide: Equatable, Sendable {
        let id: UInt
        let layout: Layout
        let shapeIDs: [UInt]
    }

    enum Contents: Sendable {
        case freeform([BoardItem])
        case keynote([Slide])
    }

    enum Target: Equatable, Sendable {
        case boardItem(BoardItem)
        case slide(id: UInt, layout: Layout)
        case shape(slideID: UInt, layout: Layout, shapeID: UInt)
    }

    struct Snapshot: Sendable {
        let documentID: UInt
        let revision: UInt
        let contents: Contents
        // nil means unknown. An empty array means explicitly deselected.
        let selection: [Target]?
    }

    enum Request: Sendable {
        case selectBoardItem(BoardKind, id: UInt? = nil)
        case selectSlide(Layout, id: UInt? = nil)
        case selectShape(on: Layout, slideID: UInt? = nil, shapeID: UInt? = nil)
        case createSlide, deleteObject
    }

    enum Scope: Sendable { case boardItem, slide, shape }

    enum Advice: Equatable, Sendable {
        case expectation(Expectation)
        case clarify(Scope)
        case reobserve(Scope)
        case unsupported
    }

    enum Evidence: Equatable, Sendable {
        case selectionMatches
        case reobserveWithoutRetry
        case stopAndReview
    }

    struct Expectation: Equatable, Sendable {
        fileprivate let documentID: UInt
        fileprivate let revision: UInt
        let target: Target

        /// Compare only supplied observations. A match says nothing about causality.
        func verify(_ next: Snapshot) -> Evidence {
            guard documentID == next.documentID else { return .stopAndReview }
            guard next.revision > revision else { return .reobserveWithoutRetry }

            // Recheck identity even when the selection still echoes the old ID.
            let pinned: Request
            switch target {
            case .boardItem(let item):
                pinned = .selectBoardItem(item.kind, id: item.id)
            case .slide(let id, let layout):
                pinned = .selectSlide(layout, id: id)
            case .shape(let slideID, let layout, let shapeID):
                pinned = .selectShape(on: layout, slideID: slideID, shapeID: shapeID)
            }
            guard case .expectation(let current) = assess(pinned, in: next),
                  current.target == target else { return .stopAndReview }
            guard let selection = next.selection else { return .reobserveWithoutRetry }
            return selection == [target] ? .selectionMatches : .stopAndReview
        }
    }

    static func assess(_ request: Request, in snapshot: Snapshot) -> Advice {
        func expect(_ target: Target) -> Advice {
            .expectation(Expectation(documentID: snapshot.documentID, revision: snapshot.revision, target: target))
        }

        // Check identity collisions across kinds and layouts, even for a single match.
        func resolve<Item>(
            _ items: [Item], scope: Scope, identity: (Item) -> UInt,
            matches: (Item) -> Bool, found: (Item) -> Advice
        ) -> Advice {
            let candidates = items.filter(matches)
            guard let candidate = candidates.first else { return .reobserve(scope) }
            guard candidates.count == 1,
                  items.count(where: { identity($0) == identity(candidate) }) == 1
            else { return .clarify(scope) }
            return found(candidate)
        }

        switch (snapshot.contents, request) {
        case let (.freeform(items), .selectBoardItem(kind, id)):
            return resolve(items, scope: .boardItem, identity: { $0.id }, matches: {
                $0.kind == kind && (id == nil || id == $0.id)
            }) { expect(.boardItem($0)) }

        case let (.keynote(slides), .selectSlide(layout, id)),
             let (.keynote(slides), .selectShape(layout, id, _)):
            return resolve(slides, scope: .slide, identity: { $0.id }, matches: {
                $0.layout == layout && (id == nil || id == $0.id)
            }) { slide in
                guard case .selectShape(_, _, let shapeID) = request else {
                    return expect(.slide(id: slide.id, layout: layout))
                }
                return resolve(slide.shapeIDs, scope: .shape, identity: { $0 }, matches: {
                    shapeID == nil || shapeID == $0
                }) { expect(.shape(slideID: slide.id, layout: layout, shapeID: $0)) }
            }

        default:
            return .unsupported
        }
    }
}
