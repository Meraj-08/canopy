import CryptoKit
import Foundation
import Testing
@testable import CanopyBrainClient

/// The checks a safety gate must not lose without a failing test.
@Suite("Native gate", .serialized)
@MainActor
struct NativeGateTests {
    // MARK: - A dialog that appears after the observation

    /// Before the dialog appeared the layer was nil. The press is refused only
    /// if the recheck now returns something else or an incomplete result.
    private func notices(_ graph: [String: [String]], focus: [String] = ["window/Tab", "window"],
                         attached: [String] = []) -> Bool {
        let now = AXActiveLayer.recheck("window", focusPath: focus, attached: attached,
                                        children: { node, _ in (graph[node] ?? [], .complete) },
                                        isTransient: { $0.hasSuffix("dialog") }, visible: { _ in true },
                                        contains: { $1.hasPrefix($0 + "/") })
        return now.0 != nil || now.1 != .complete
    }

    @Test func unchangedWindowStaysUsable() {
        #expect(!notices(["window": ["window/Tab", "window/group"], "window/group": ["window/group/text"]]))
    }

    @Test func lateSheetIsNoticed() {
        #expect(notices(["window": ["window/Tab"]], attached: ["window/dialog"]))
    }

    @Test func lateDirectDialogIsNoticed() {
        #expect(notices(["window": ["window/Tab", "window/dialog"]]))
    }

    @Test func lateNestedDialogWithFocusIsNoticed() {
        #expect(notices(["window": ["window/Tab", "window/group"], "window/group": ["window/group/dialog"]],
                        focus: ["window/group/dialog/OK", "window/group/dialog", "window/group", "window"]))
    }

    /// `observe` finds this dialog by scanning the whole window. The recheck must too.
    @Test func lateNestedDialogWithoutFocusIsNoticed() {
        #expect(notices(["window": ["window/Tab", "window/group"], "window/group": ["window/group/dialog"]]))
    }

    @Test func partialLayerChecksBlock() {
        for status in [AXScanStatus.unavailable, .truncated] {
            let result = AXActiveLayer.recheck(0, focusPath: [], attached: [],
                children: { node, _ in node == 0 ? ([1], .complete) : ([], status) },
                isTransient: { _ in false }, visible: { _ in true }, contains: { _, _ in false })
            #expect(result.1 == status)
        }
        var budget = true
        let timed = AXActiveLayer.recheck(0, focusPath: [], attached: [], withinBudget: { budget },
            children: { _, _ in ([], .complete) }, isTransient: { _ in budget = false; return false },
            visible: { _ in true }, contains: { _, _ in false })
        #expect(timed.1 == .truncated)
    }

    @Test func largeWindowRecheckCost() {
        // Compare routing + final write on the same tree. No AX IPC in this fixture.
        var visits = 0
        func children(_ node: Int) -> [Int] {
            visits += 1
            return [2 * node + 1, 2 * node + 2].filter { $0 < 400 }
        }
        func measure(_ check: () -> Bool) -> Duration {
            let start = ContinuousClock.now
            for _ in 0..<100 {
                let allowed = check() && check()
                #expect(allowed)
            }
            return start.duration(to: .now) / 100
        }
        let old = measure {
            let direct = children(0).filter { $0 == 400 }
            return AXActiveLayer.select(direct, contains: { _, _ in false }).1 == .complete
        }
        #expect(visits == 200)
        visits = 0
        let new = measure {
            let result = AXActiveLayer.recheck(0, focusPath: [], attached: [], limit: 400,
                children: { node, _ in (children(node), .complete) },
                isTransient: { $0 == 400 }, visible: { _ in true }, contains: { _, _ in false })
            return result.1 == .complete && result.0 == nil
        }
        #expect(visits == 80_000)
        print("400-node fixture per action before", old, "after", new, "added", new - old)
    }
}
