import ApplicationServices
import Testing
@testable import CanopyBrainClient

@MainActor
struct InterruptionGuardTests {
    @Test func retirementBetweenWritesCancelsNativeChildBeforeConsumerReturns() async throws {
        var slot = NativeActionSlot()
        let (started, signal) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        var writes = 0
        let pending = slot.begin {
            writes += 1
            // Ignore cancellation until the synthetic native operation returns.
            await withCheckedContinuation { continuation in
                signal.yield(continuation)
            }
            guard !Task.isCancelled else { return .failure("Retired") }
            writes += 1
            return .success("Second write")
        }
        let child = try #require(pending)
        var iterator = started.makeAsyncIterator()
        let resume = await iterator.next()
        let stop = #"{"session":"s","type":"task.updated","data":{"task":{"status":"stopped","interrupted_cmd_id":"0001"}}}"#
        let stale = slot.receive(stop, sessionID: "other")
        #expect(stale == nil)
        #expect(!child.isCancelled)
        let event = slot.receive(stop, sessionID: "s")
        #expect(event == .interruptedMutation(command: "0001"))
        #expect(child.isCancelled)
        #expect(slot.busy)
        resume?.resume()
        let result = await child.value
        #expect(!result.ok)
        #expect(writes == 1)
        slot.returned()
        #expect(!slot.busy)
        let replay = slot.begin { .success("Unexpected admission") }
        #expect(replay == nil)
    }

    @Test func retirementBeforeChildStartsPreventsFirstWrite() async throws {
        var slot = NativeActionSlot()
        var writes = 0
        let pending = slot.begin {
            writes += 1
            return .success("Unexpected write")
        }
        // Both this test and the child use MainActor. No suspension before retirement.
        slot.retire()
        let child = try #require(pending)
        let result = await child.value
        #expect(!result.ok)
        #expect(writes == 0)
    }

    @Test func legacyUndoTimeoutAlsoRetiresAdmission() {
        var slot = NativeActionSlot()
        let stop = #"{"session":"s","type":"undo.result","data":{"status":"timeout","interrupted_cmd_id":"0002"}}"#
        let event = slot.receive(stop, sessionID: "s")
        #expect(event == .interruptedMutation(command: "0002"))
        let replay = slot.begin { .success("Unexpected admission") }
        #expect(replay == nil)
    }

    @Test func workflowWaitsForMatchingNativeReturnEvenAfterFlagsReset() throws {
        var state = ActionInterruption()
        let pending = state.begin(session: "old", command: "0001")
        let ticket = try #require(pending)
        state.stop()
        #expect(!state.permitsLocalWorkflow(agentRunning: false, liveEnabled: false))
        state.returned(.init(session: "other", command: "0001"))
        #expect(!state.permitsLocalWorkflow(agentRunning: false, liveEnabled: false))
        state.returned(ticket)
        #expect(state.permitsLocalWorkflow(agentRunning: false, liveEnabled: false))
        #expect(state.needsObservation)
        #expect(!state.permitsLocalWorkflow(agentRunning: true, liveEnabled: false))
        #expect(!state.permitsLocalWorkflow(agentRunning: false, liveEnabled: true))
    }

    @Test func recoveryRequiresMatchingProcessWindowAndReadableControls() {
        // Opaque local handles only. No AX attribute reads or writes.
        let window = AXUIElementCreateApplication(getpid())
        let other = AXUIElementCreateSystemWide()
        let target = RecoveryTarget(bundleID: "fixture", pid: 42, window: window)
        func observation(_ bundle: String = "fixture", secure: Bool = false, enabled: Bool = true,
                         frame: [Double] = [0, 0, 400, 300]) -> DesktopObservation {
            .init(bundleID: bundle, elements: [
                .init(ref: 1, role: "AXTextArea", label: "", frame: frame,
                      enabled: enabled, secure: secure)
            ])
        }
        #expect(!target.accepts(.init(bundleID: "fixture", elements: []), pid: 42, window: window))
        #expect(!target.accepts(observation("other"), pid: 42, window: window))
        #expect(!target.accepts(observation(), pid: 43, window: window))
        #expect(!target.accepts(observation(), pid: 42, window: nil))
        #expect(!target.accepts(observation(), pid: 42, window: other))
        #expect(!target.accepts(observation(secure: true), pid: 42, window: window))
        #expect(!target.accepts(observation(enabled: false), pid: 42, window: window))
        for badFrame: [Double] in [[], [0, 0, 0, 0], [.nan, 0, 100, 100]] {
            #expect(!target.accepts(observation(frame: badFrame), pid: 42, window: window))
        }
        #expect(target.accepts(observation(), pid: 42, window: window))
    }
}
