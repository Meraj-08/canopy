import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Multidisplay window placement")
struct WindowExecutionTests {
    private let main = WindowDisplay(id: 1,
        cocoaBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visible: CGRect(x: 0, y: 50, width: 1440, height: 825), primaryTop: 900)
    private let aboveLeft = WindowDisplay(id: 2,
        cocoaBounds: CGRect(x: -1920, y: 200, width: 1920, height: 1080),
        visible: CGRect(x: -1860, y: 200, width: 1860, height: 1040), primaryTop: 900)
    private let initial = CGRect(x: 100, y: 80, width: 800, height: 600)

    private func resolve(_ value: String) -> CGRect? {
        WindowDisplay.destination(value, window: initial, displays: [main, aboveLeft])
    }

    @Test func namedDisplayUsesItsOwnDockAndMenuBar() {
        #expect(main.workArea == CGRect(x: 0, y: 25, width: 1440, height: 825))
        #expect(aboveLeft.workArea == CGRect(x: -1860, y: -340, width: 1860, height: 1040))
        #expect(resolve("left on display 2") == CGRect(x: -1860, y: -340, width: 930, height: 1040))
        #expect(resolve("top right on display 2") == CGRect(x: -930, y: -340, width: 930, height: 520))
        #expect(resolve("maximize on display 1") == main.workArea)
        #expect(resolve("maximize") == main.workArea)
        #expect(resolve("center on display 2") == CGRect(x: -1330, y: -120, width: 800, height: 600))
    }

    @Test func exactFrameIsGlobalAndNeverClamped() {
        #expect(resolve("frame -950 -310 750 550") == CGRect(x: -950, y: -310, width: 750, height: 550))
        #expect(resolve("frame 0 25 1440 825") == main.workArea)
        #expect(resolve("frame 100 80 800 600") == initial)
        #expect(resolve("frame 20 25 160 100") != nil)
    }

    @Test func refuseInvalidPlacement() {
        let invalid = [
            "", "left on display 0", "right on display 3", "center on display -1",
            "left on display 2 extra", "left on display 1.5", "display 1", "frame",
            "frame -400 80 800 600", "frame 20 30 2000 700", "frame 20 20 500 300",
            "frame 300 30 -400 400", "frame 10 25 5 300", "frame 10 25 400 0",
            "frame 50 50 500", "frame 50 50 500 500 trailing", "frame nan 50 500 500",
            "frame 9999999999999999999999999 40 500 500", "left on display 999999999999999999999"
        ]
        for request in invalid {
            #expect(resolve(request) == nil, "Unexpectedly accepted \(request)")
        }
        #expect(WindowDisplay.destination("left", window: initial, displays: []) == nil)
    }

    @Test func disconnectedMonitorBlocksUndo() {
        let original = CGRect(x: -1000, y: -150, width: 600, height: 400)
        #expect(WindowDisplay.canRestore(original, on: aboveLeft.id, displays: [main, aboveLeft]))
        #expect(!WindowDisplay.canRestore(original, on: aboveLeft.id, displays: [main]))
        #expect(!WindowDisplay.canRestore(original, on: aboveLeft.id, displays: []))
        #expect(!WindowDisplay.canRestore(initial.offsetBy(dx: 0, dy: -80), on: main.id, displays: [main]))
    }

    @Test @MainActor func undoRequiresExactSessionWindowProcessAndPlacement() {
        // Construct handles only. No calls into the accessibility server or other apps.
        let window = AXUIElementCreateApplication(getpid())
        let different = AXUIElementCreateSystemWide()
        let history = WindowHistory()
        let bundle = "com.example.test"
        let frame = main.workArea
        let change = WindowHistory.Change(window: window, pid: getpid(), bundle: bundle, original: initial,
                                          originalDisplay: main.id, applied: frame, appliedDisplay: main.id)
        history.record(change)
        #expect(history.pending(window: different, pid: getpid(), bundle: bundle, frame: frame, displays: [main]) == nil)
        #expect(history.pending(window: window, pid: 0, bundle: bundle, frame: frame, displays: [main]) == nil)
        #expect(history.pending(window: window, pid: getpid(), bundle: "*", frame: frame, displays: [main]) == nil)
        #expect(history.pending(window: window, pid: getpid(), bundle: bundle, frame: initial, displays: [main]) == nil)
        #expect(WindowHistory().pending(window: window, pid: getpid(), bundle: bundle, frame: frame, displays: [main]) == nil)
        #expect(history.pending(window: window, pid: getpid(), bundle: bundle, frame: frame, displays: [main])?.original == initial)
        history.restored()
        #expect(history.pending(window: window, pid: getpid(), bundle: bundle, frame: frame, displays: [main]) == nil)
    }

    @Test @MainActor func onlyOneWindowOperationCanBeInFlight() {
        let history = WindowHistory()
        #expect(history.begin())
        #expect(!history.begin())
        history.finish()
        #expect(history.begin())
        history.finish()
    }

    @Test func restoreRequiresEntireFrameOnOriginalDisplay() {
        #expect(WindowDisplay.canRestore(main.workArea, on: main.id, displays: [aboveLeft, main]))
        #expect(!WindowDisplay.canRestore(initial, on: aboveLeft.id, displays: [main]))
        for invalid in [main.workArea.offsetBy(dx: -1, dy: 0), main.workArea.offsetBy(dx: 1, dy: 0),
                        main.workArea.offsetBy(dx: 0, dy: -1), main.workArea.offsetBy(dx: 0, dy: 1),
                        CGRect.zero, .infinite, initial.offsetBy(dx: -300, dy: 0)] {
            #expect(!WindowDisplay.canRestore(invalid, on: main.id, displays: [main, aboveLeft]))
        }
    }

    @MainActor private func plan() -> WindowHistory.Change {
        .init(window: AXUIElementCreateApplication(getpid()), pid: getpid(), bundle: "test",
              original: initial, originalDisplay: main.id,
              applied: aboveLeft.workArea, appliedDisplay: aboveLeft.id)
    }

    @Test @MainActor func verifiedMoveTracksReadbackAndDestinationIdentity() async {
        let change = plan()
        let history = WindowHistory()
        let actual = change.applied.insetBy(dx: 1, dy: 1)
        let result = await WindowPlacement.perform(change, from: initial, undo: false, history: history,
            displays: { [main, aboveLeft] }, write: { true }, read: { actual })
        #expect(result.ok && result.verified)
        let replacement = WindowDisplay(id: 3, cocoaBounds: CGRect(x: -1920, y: 200, width: 1920, height: 1080),
                                        visible: CGRect(x: -1860, y: 200, width: 1860, height: 1040), primaryTop: 900)
        #expect(history.pending(window: change.window, pid: getpid(), bundle: "test",
                                frame: actual, displays: [main, replacement]) == nil)
        #expect(history.pending(window: change.window, pid: getpid(), bundle: "test",
                                frame: actual, displays: [aboveLeft, main])?.applied == actual)
    }

    @Test @MainActor func partialWriteAndFailedUndoPreserveOriginal() async throws {
        let history = WindowHistory()
        let change = plan()
        let screens = [main, aboveLeft]
        let partial = initial.insetBy(dx: 30, dy: 20)
        let result = await WindowPlacement.perform(change, from: initial, undo: false, history: history,
                                                   displays: { screens }, write: { false }, read: { partial })
        #expect(!result.ok && !result.verified)
        func pending(_ frame: CGRect) -> WindowHistory.Change? {
            history.pending(window: change.window, pid: getpid(), bundle: "test", frame: frame, displays: screens)
        }
        #expect(pending(change.applied) == nil)
        let retry = try #require(pending(partial))
        let second = partial.offsetBy(dx: 20, dy: 0)
        let failed = await WindowPlacement.perform(retry, from: partial, undo: true, history: history,
                                                   displays: { screens }, write: { false }, read: { second })
        #expect(!failed.ok)
        #expect(pending(partial) == nil)
        let remaining = try #require(pending(second))
        #expect(remaining.original == initial)
        let restored = await WindowPlacement.perform(remaining, from: second, undo: true, history: history,
                                                     displays: { screens }, write: { true }, read: { initial })
        #expect(restored.verified)
        #expect(pending(second) == nil)
        #expect(pending(partial) == nil)
    }

    @Test @MainActor func cancellationAfterWriteRetainsObservedFrame() async {
        await Task { @MainActor in
            let change = plan()
            let history = WindowHistory()
            let partial = aboveLeft.workArea.insetBy(dx: 50, dy: 50)
            let result = await WindowPlacement.perform(change, from: initial, undo: false, history: history,
                displays: { [main, aboveLeft] }, write: {
                    withUnsafeCurrentTask { $0?.cancel() }
                    return true
                }, read: { partial })
            #expect(!result.ok)
            #expect(history.pending(window: change.window, pid: getpid(), bundle: "test",
                                    frame: partial, displays: [aboveLeft, main])?.original == initial)
        }.value
    }

    @Test @MainActor func timeoutRecordsClampedFrameOnly() async {
        let change = plan()
        let history = WindowHistory()
        let clamped = aboveLeft.workArea.insetBy(dx: 20, dy: 20)
        let result = await WindowPlacement.perform(change, from: initial, undo: false, history: history,
            displays: { [main, aboveLeft] }, write: { true }, read: { clamped })
        #expect(!result.verified)
        let replacement = WindowDisplay(id: 3, cocoaBounds: CGRect(x: 0, y: 0, width: 1440, height: 900),
                                        visible: CGRect(x: 0, y: 50, width: 1440, height: 825), primaryTop: 900)
        #expect(history.pending(window: change.window, pid: getpid(), bundle: "test",
                                frame: clamped, displays: [replacement, aboveLeft]) == nil)
        #expect(history.pending(window: change.window, pid: getpid(), bundle: "test",
                                frame: clamped, displays: [main, aboveLeft])?.original == initial)
    }

    @Test @MainActor func missingDisplayPreventsWriteAndUnreadableFailureLeavesHistoryAlone() async {
        let change = plan()
        let history = WindowHistory()
        for screens in [[main], [main, aboveLeft]] {
            var wrote = false
            let result = await WindowPlacement.perform(change, from: initial, undo: false, history: history,
                displays: { screens }, write: { wrote = true; return false }, read: { nil })
            #expect(wrote == (screens.count == 2))
            #expect(!result.ok)
            #expect(history.pending(window: change.window, pid: getpid(), bundle: "test",
                                    frame: change.applied, displays: [main, aboveLeft]) == nil)
        }
    }
}
