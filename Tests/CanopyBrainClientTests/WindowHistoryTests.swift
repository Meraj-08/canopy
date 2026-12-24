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

    @Test func unsignedPlacementNeverRecordsUndo() async throws {
        let wire = #"{"cmd_id":"move","kind":"move_window","args":{"app":"TextEdit","position":"left"}}"#
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(wire.utf8))
        let history = WindowHistory {
            Issue.record("An unsigned move must stop before reading window state")
            return .init(displays: [], focusedWindow: nil)
        }
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let result = await WindowPlacement.apply(action, to: a, bundle: "com.apple.TextEdit",
                                                 history: history, authority: gate)
        #expect(!result.ok && result.dispatchCertainty == .notSent)
        #expect(!history.hasRecordedPlacement && !gate.hasUnresolvedWrite)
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

extension WindowHistoryTests {
    private func layout(scale: CGFloat, above: Bool) -> [WindowDisplay] {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let other = CGRect(x: above ? 0 : -1281, y: above ? 900 : 180, width: 1281, height: 1024)
        return [
            WindowDisplay(cocoaBounds: primary, visible: primary.insetBy(dx: 0, dy: 25),
                          primaryTop: 900, id: 10, scale: scale == 1 ? 2 : 1),
            WindowDisplay(cocoaBounds: other, visible: other.insetBy(dx: 10, dy: 31),
                          primaryTop: 900, id: 20, scale: scale)
        ]
    }

    @Test(arguments: [true, false])
    func unplugAfterRecordingDropsPartialUndo(unplug: Bool) throws {
        var displays = layout(scale: 2, above: true)
        let target = displays[1].workArea.insetBy(dx: 10, dy: 10)
        let history = WindowHistory { .init(displays: displays, focusedWindow: nil) }
        try #require(history.begin())
        defer { history.finish() }
        try #require(history.record(change(a, original, target)))
        if unplug { displays.removeLast() }
        let result = WindowPlacement.recordedPlacement(.partialPlacement("Clamped"), history: history)
        #expect(result.partialChange == !unplug)
        #expect(history.hasRecordedPlacement == !unplug)
        #expect((pending(history, a, target) != nil) == !unplug)
        if unplug {
            #expect(result.message.contains("display setup changed"))
            #expect(!result.retryable && !result.verified)
        }
    }

    @Test(arguments: [CGFloat(1), 2], [false, true])
    func tilesAndUndoAcrossDisplays(scale: CGFloat, above: Bool) throws {
        let screens = layout(scale: scale, above: above)
        let history = WindowHistory { .init(displays: screens, focusedWindow: nil) }
        let display = screens[1]
        func tile(_ side: String) throws -> CGRect {
            try #require(WindowDisplay.resolveDestination("\(side) on display 2", window: original,
                                                         displays: screens, pixelAligned: true)).frame
        }
        let left = try tile("left")
        let right = try tile("right")
        #expect(left.maxX == right.minX)
        #expect(left.union(right) == display.workArea)
        #expect(right.minY < 0)
        #expect(above || right.minX < 0)
        let pixels = display.axToBackingPixels(right)
        #expect(pixels.integral == pixels)
        #expect(display.backingPixelsToAX(pixels) == right)

        var frame = original
        func move(to target: CGRect, on destination: WindowDisplay) throws {
            let before = frame
            let completed = WindowPlacement.applySteps(from: before, to: target, history: history) { step in
                switch step {
                case .resize(let size): frame.size = size
                case .move(let point): frame.origin = point
                }
                return true
            }
            try #require(completed)
            #expect(WindowPlacement.verifyMove(requested: target, actual: frame, original: before,
                                               targetDisplay: destination, displays: screens).isVerified)
        }
        #expect(history.begin())
        try move(to: right, on: display)
        #expect(history.record(change(a, original, frame)))
        history.finish()
        #expect(history.begin())
        let inverse = try #require(pending(history, a, frame))
        try move(to: inverse.original, on: screens[0])
        #expect(frame == original)
        history.restored()
        #expect(!history.hasRecordedPlacement)
        history.finish()
    }

    @Test(arguments: [false, true], [false, true])
    func layoutChangeHaltsRemainingWrites(undo: Bool, unplug: Bool) throws {
        let initial = layout(scale: 2, above: false)
        var screens = initial
        let history = WindowHistory { .init(displays: screens, focusedWindow: nil) }
        let target = initial[1].workArea
        #expect(history.begin())
        #expect(history.record(change(a, original, target)))
        history.finish()
        #expect(history.begin())
        if undo { try #require(pending(history, a, target) != nil) }
        var writes = 0
        let completed = WindowPlacement.applySteps(from: undo ? target : original, to: undo ? original : target,
                                                   history: history) { _ in
            writes += 1
            screens = unplug ? [initial[0]] : layout(scale: 1, above: false)
            return true
        }
        #expect(!completed && writes == 1)
        #expect(!WindowPlacement.verifyMove(requested: target, actual: target, original: original,
                                            targetDisplay: initial[1], displays: screens).isVerified)
        #expect(history.displayChanged && !history.hasRecordedPlacement)
        screens = initial
        #expect(!history.displaysUnchanged())
        #expect(pending(history, a, target) == nil)
        history.finish()
    }
}
