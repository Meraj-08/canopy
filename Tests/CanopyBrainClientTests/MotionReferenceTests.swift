import Foundation
import Testing
@testable import CanopyBrainClient

struct MotionReferenceTests {
    enum Tree: CaseIterable {
        case original, wrongWindow, missing, replacement, twin, duplicate, cycle, changedRole
        case reparented, transientReparent, conflictingParent, missingRole, truncated, unavailable, ambiguous, limit, cancelled
    }

    @Test(arguments: Tree.allCases)
    func compare(_ tree: Tree) throws {
        let reference = try #require(MotionReference(.init(element: 1, role: "AXCanvas", frame: .zero,
                                                           parents: [2, 3])))
        var edges = [3: [2], 2: [1]]
        var parents = [2: 3, 1: 2, 4: 2]
        switch tree {
        case .missing: edges[2] = []
        case .replacement: edges[2] = [4]
        case .twin: edges[2] = [1, 4]
        case .duplicate: edges[2] = [1, 1]
        case .cycle: edges[1] = [2]
        case .reparented, .transientReparent:
            edges = [3: [2, 1]]
            parents[1] = 3
        case .conflictingParent: parents[1] = 3
        default: break
        }
        let result = reference.matches(window: tree == .wrongWindow ? 5 : 3, limit: tree == .limit ? 2 : 8,
            current: { tree != .cancelled }, readRole: { node in
                if node == 3 { return "AXWindow" }
                if node == 2 { return tree == .missingRole ? nil : "AXGroup" }
                return tree == .changedRole ? "AXImage" : "AXCanvas"
            }, parent: { node in
                let result = parents[node]
                if tree == .transientReparent && node == 1 { parents[node] = 2 }
                return result
            }, children: { node, _ in
                if node == 1 {
                    if tree == .truncated { return ([], .truncated) }
                    if tree == .unavailable { return ([], .unavailable) }
                    if tree == .ambiguous { return ([], .ambiguous) }
                }
                return (edges[node] ?? [], .complete)
            })
        #expect(result == (tree == .original))
    }

    @Test func rejectsIncompleteOriginal() {
        for parents: [AnyHashable] in [[], [1], Array(2...66).map(AnyHashable.init)] {
            #expect(MotionReference(.init(element: 1, role: "AXCanvas", frame: .zero, parents: parents)) == nil)
        }
    }
}
