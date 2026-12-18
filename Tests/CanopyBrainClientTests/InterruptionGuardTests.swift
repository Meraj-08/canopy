import ApplicationServices
import Testing
import Foundation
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

    @Test func conflictingOrLateOutcomeCannotDiscardRecoveryIdentity() throws {
        var state = ActionInterruption()
        let window = AXUIElementCreateApplication(getpid())
        state.rememberTarget(RecoveryTarget(bundleID: "fixture", pid: 42, window: window))
        _ = state.acceptLifecycle(.taskStarted(mode: .drive, target: nil, turn: "t"))
        let pending = state.begin(session: "s", command: "0001")
        state.returned(try #require(pending))
        _ = state.acceptLifecycle(.taskUpdated(status: "completed", summary: "", turn: "t"))
        state.stop(serverReportedChange: true)
        state.stop()
        _ = state.acceptLifecycle(.taskSettled(turn: "t"))
        state.rememberTarget(nil)
        #expect(state.needsObservation)
        #expect(state.recoveryTarget?.window == window)
        let request = state.beginRecovery()
        let id = try #require(request)
        _ = state.recoveryProgress(id: id)
        _ = state.recoveryProgress(id: id, acceptedBundle: "fixture")
        #expect(state.recoveryTarget == nil)
    }

    @Test func retirementAfterNativeReturnBlocksLateDelivery() async throws {
        var slot = NativeActionSlot()
        let pending = slot.begin { .success("Done") }
        let child = try #require(pending)
        _ = await child.value
        slot.returned()
        try slot.requireDelivery()
        let stop = #"{"session":"s","type":"task.updated","data":{"task":{"status":"stopped","interrupted_cmd_id":"0001"}}}"#
        _ = slot.receive(stop, sessionID: "s")
        #expect(throws: CancellationError.self) { try slot.requireDelivery() }
    }

    @Test func recoveryNeedsPositiveEnabledEvidence() {
        #expect(RecoveryTarget.controlEnabled(kCFBooleanTrue, forRecovery: true))
        #expect(!RecoveryTarget.controlEnabled(kCFBooleanFalse, forRecovery: true))
        #expect(!RecoveryTarget.controlEnabled(nil, forRecovery: true))
        #expect(!RecoveryTarget.controlEnabled(NSNumber(value: 2), forRecovery: true))
        #expect(RecoveryTarget.controlEnabled(nil, forRecovery: false))
    }

    @Test func recoveryRequiresFiniteWindowGeometry() {
        #expect(RecoveryTarget.validFrame(CGRect(x: -800, y: 10, width: 640, height: 480)))
        for frame in [CGRect.zero, .infinite, .null,
                      CGRect(x: 0, y: 0, width: -1, height: 300),
                      CGRect(x: CGFloat.nan, y: 0, width: 400, height: 300),
                      CGRect(x: 0, y: CGFloat.infinity, width: 400, height: 300),
                      CGRect(x: 0, y: 0, width: CGFloat.infinity, height: 300),
                      CGRect(x: 0, y: 0, width: 400, height: CGFloat.nan)] {
            #expect(!RecoveryTarget.validFrame(frame))
        }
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
