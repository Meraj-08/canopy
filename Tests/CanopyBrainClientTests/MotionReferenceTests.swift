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

    @Test(arguments: ["original", "childTimeout", "ancestorTimeout", "lateSetup", "lateRead", "missing"])
    func boundedParentReads(_ scenario: String) throws {
        // Distinct AX proxies can represent the same element. Configure the actual proxy
        // returned by each read, including the one received during the final ascent.
        struct Handle: Hashable {
            let id: Int
            var fresh = false
            static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
            func hash(into hasher: inout Hasher) { hasher.combine(id) }
        }
        let window = Handle(id: 3), group = Handle(id: 2), target = Handle(id: 1)
        let reference = try #require(MotionReference(.init(element: AnyHashable(target), role: "AXCanvas",
            frame: .zero, parents: [AnyHashable(group), AnyHashable(window)])))
        let deadline = ContinuousClock.now + .milliseconds(700)
        let budget = AXReadBudget(deadline: deadline)
        var time = deadline - .milliseconds(700)
        var trace: [String] = []
        let matched = reference.matches(window: window, limit: 3, current: { true },
            readRole: { $0 == target ? "AXCanvas" : "AXGroup" }, parent: { handle in
                budget.motionParent(of: handle, now: { time }, configure: { node, seconds in
                    trace.append(node.fresh ? "set fresh" : "set \(node.id)")
                    #expect(seconds > 0 && seconds <= 0.04)
                    if node.fresh { #expect(seconds <= 0.005) }
                    if scenario == "lateSetup" { time = deadline }
                    return scenario != "childTimeout" && !(scenario == "ancestorTimeout" && node.fresh)
                }, read: { node in
                    trace.append(node.fresh ? "read fresh" : "read \(node.id)")
                    if scenario == "lateRead" { time = deadline }
                    if scenario == "missing" { return nil }
                    if node == target && scenario != "lateRead" { time = deadline - .milliseconds(5) }
                    return node == target ? Handle(id: 2, fresh: true) : window
                })
            }, children: { node, _ in
                (node == window ? [group] : node == group ? [target] : [], .complete)
            })
        #expect(matched == (scenario == "original"))
        let steps = ["set 2", "read 2", "set 1", "read 1", "set 1", "read 1", "set fresh", "read fresh"]
        let count = switch scenario {
        case "childTimeout", "lateSetup": 1
        case "missing", "lateRead": 2
        case "ancestorTimeout": 7
        default: 8
        }
        #expect(trace == Array(steps.prefix(count)))
    }

    @Test func rejectsIncompleteOriginal() {
        for parents: [AnyHashable] in [[], [1], Array(2...66).map(AnyHashable.init)] {
            #expect(MotionReference(.init(element: 1, role: "AXCanvas", frame: .zero, parents: parents)) == nil)
        }
    }
}
