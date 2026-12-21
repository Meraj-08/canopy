import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor struct WindowHistoryTests {
    private let a = AXUIElementCreateApplication(100)
    private let b = AXUIElementCreateApplication(101)
    private let original = CGRect(x: 50, y: 50, width: 400, height: 300)
    private let moved = CGRect(x: 100, y: 70, width: 400, height: 300)
    private let resized = CGRect(x: 100, y: 70, width: 500, height: 400)

    private func change(_ window: AXUIElement, _ from: CGRect, _ to: CGRect,
                        _ id: String = "A") -> WindowHistory.Change {
        .init(originID: id, sessionID: "test", window: window, pid: 100, bundle: "test", original: from, applied: to)
    }

    private func pending(_ history: WindowHistory, _ window: AXUIElement, _ frame: CGRect,
                         _ id: String? = "A") -> WindowHistory.Change? {
        history.pending(originID: id, sessionID: "test", window: window, pid: 100, bundle: "test", frame: frame)
    }

    @Test func undoRequiresTheGlobalTopEntry() {
        let history = WindowHistory()
        history.record(change(a, original, moved))
        history.record(change(b, original, resized, "B"))
        history.record(change(a, moved, resized, "C"))
        #expect(pending(history, b, resized, "B") == nil)
        #expect(pending(history, a, resized, "C")?.original == moved)
        history.restored()
        #expect(pending(history, b, resized, "B")?.original == original)
        history.restored()
        #expect(pending(history, a, moved)?.original == original)
    }

    @Test func partialResizeCannotUndoTheEarlierVerifiedPlacement() {
        let history = WindowHistory()
        history.record(change(a, original, moved))
        history.record(change(a, moved, resized, "B"))
        #expect(pending(history, a, resized, "A") == nil)
        #expect(pending(history, a, moved, "A") == nil)
        #expect(pending(history, a, resized, nil) == nil)
        history.restored()
        #expect(pending(history, a, resized, "B")?.original == moved)

        history.invalidate()
        history.restored()
        #expect(pending(history, a, resized, "B") == nil)
        #expect(pending(history, a, moved, "A") == nil)
    }

    @Test func rejectsEvenSmallManualEditsAndNeverFallsBackToOlderFrames() {
        let history = WindowHistory()
        history.record(change(a, original, moved))
        history.record(change(a, moved, resized))
        #expect(pending(history, a, moved) == nil)
        #expect(pending(history, a, resized.offsetBy(dx: 1, dy: 0)) == nil)
        var changed = resized
        changed.size.height += 1
        #expect(pending(history, a, changed) == nil)
        history.restored()
        #expect(pending(history, a, resized)?.original == moved)
    }

    @Test func invalidOrUnrelatedSnapshotsCannotProduceAnInverse() {
        let history = WindowHistory()
        let before = change(a, original, moved).before
        let after = change(b, original, moved).after
        history.record(.init(originID: "A", sessionID: "test", before: before, after: after))
        history.record(change(a, .zero, moved))
        history.record(change(b, moved, moved))
        #expect(pending(history, a, moved) == nil)
        #expect(pending(history, b, moved) == nil)
    }

    @Test func boundedEvictionIsGlobal() {
        let history = WindowHistory(capacity: 2)
        history.record(change(b, original, moved))
        history.record(change(a, original, moved))
        history.record(change(a, moved, resized))
        #expect(pending(history, b, moved) == nil)
        #expect(pending(history, a, resized)?.original == moved)
    }

    @Test func capturesFocusAndBothDisplaysAndRejectsReplacement() throws {
        func display(_ id: UInt32, _ x: CGFloat) -> WindowDisplay {
            let bounds = CGRect(x: x, y: 0, width: 800, height: 600)
            return WindowDisplay(cocoaBounds: bounds, visible: bounds, primaryTop: 600, id: id)
        }
        let left = display(1, 0), right = display(2, 800)
        let destination = moved.offsetBy(dx: 800, dy: 0)
        var contexts = [
            WindowHistory.Context(displays: [left, right], focusedWindow: a),
            WindowHistory.Context(displays: [left, right], focusedWindow: b),
            WindowHistory.Context(displays: [right, left], focusedWindow: a),
            WindowHistory.Context(displays: [display(3, 0), right], focusedWindow: a),
            WindowHistory.Context(displays: [left, display(4, 800)], focusedWindow: a),
            WindowHistory.Context(displays: [left, right, display(5, 1600)], focusedWindow: a)
        ]
        let history = WindowHistory { contexts.removeFirst() }
        #expect(history.begin())
        history.record(change(a, original, destination))
        history.finish()
        #expect(history.begin())
        let inverse = try #require(pending(history, a, destination))
        #expect(inverse.before.focused == true && inverse.after.focused == false)
        #expect(inverse.before.display == left && inverse.after.display == right)
        history.finish()
        for _ in 0..<3 {
            #expect(history.begin())
            #expect(pending(history, a, destination) == nil)
            history.finish()
        }
    }
}
