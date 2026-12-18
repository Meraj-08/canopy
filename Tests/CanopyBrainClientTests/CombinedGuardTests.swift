import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct CombinedGuardTests {
    // Hold the editor or slider at its original value after one synthetic write.
    // Retirement must preempt verification even when a later read would match.
    @Test(arguments: ["press", "drag"])
    func retireDuringReadback(kind: String) async throws {
        var native = NativeActionSlot()
        let (started, signal) = AsyncStream<Void>.makeStream()
        var writes = 0
        var changed = false
        let pending = native.begin {
            defer { signal.finish() }
            if kind == "press" {
                let executor = DesktopActionExecutor(ownerToken: "offline")
                return await executor.executeSelection("shift+left", read: {
                    ("abcd", changed ? NSRange(location: 1, length: 1) : NSRange(location: 2, length: 0))
                }, write: { _ in
                    writes += 1
                    signal.yield()
                    return true
                })
            }
            typealias Slider = AXPresentationPolicy.Slider
            let old = Slider(minimum: 0, maximum: 100, value: 10)
            return await AXPresentationControls.adjustSlider(
                old, label: "Zoom", percent: "50", stillCurrent: { true }, unique: { true },
                read: { changed ? Slider(minimum: 0, maximum: 100, value: 50) : old },
                write: { _ in
                    writes += 1
                    signal.yield()
                    return true
                })
        }
        let child = try #require(pending)
        var iterator = started.makeAsyncIterator()
        guard let _ = await iterator.next() else {
            Issue.record("Expected a synthetic write")
            return
        }
        let wire = #"{"session":"s","type":"task.updated","data":{"task":{"status":"stopped","interrupted_cmd_id":"0001"}}}"#
        let event = native.receive(wire, sessionID: "s")
        #expect(event == .interruptedMutation(command: "0001"))
        changed = true
        let result = await child.value
        native.returned()
        #expect(child.isCancelled)
        #expect(writes == 1)
        #expect(!result.ok && !result.verified && !result.retryable && !result.partialChange)
        let data = result.wire(id: "0001")
        #expect(data["edit_effect"] == nil && data["windows"] == nil)
        let retry = native.begin { .success("unexpected replay") }
        #expect(retry == nil)
    }

    @Test func humanCheckMarkerCannotSatisfyRecovery() {
        let marker = AXElementSnapshot(ref: 1, role: "AXStaticText", label: "Human verification",
                                       frame: [0, 0, 0, 0], enabled: false)
        let window = AXUIElementCreateApplication(getpid())
        let target = RecoveryTarget(bundleID: "fixture", pid: 42, window: window)
        let snapshot = DesktopObservation(bundleID: "fixture", elements: [marker])
        #expect(AXControlPolicy.humanCheck(in: marker.label))
        #expect(!target.accepts(snapshot, pid: 42, window: window))
    }
}
