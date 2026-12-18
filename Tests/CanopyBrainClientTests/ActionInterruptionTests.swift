import Testing
@testable import CanopyBrainClient

@MainActor
struct ActionInterruptionTests {
    private func recover(_ fence: inout ActionInterruption) throws {
        let request = fence.beginRecovery()
        let id = try #require(request)
        _ = fence.recoveryProgress(id: id)
        _ = fence.recoveryProgress(id: id, acceptedBundle: "fixture")
    }

    @Test func stopBeforeNativeReturnsRequiresDrainThenObservation() throws {
        var fence = ActionInterruption()
        fence.rememberTarget(.init(bundleID: "fixture", pid: 42, window: nil))
        let oldTicket = fence.begin(session: "old", command: "0001")
        let old = try #require(oldTicket)
        fence.stop()
        #expect(fence.draining)
        let tooEarly = fence.beginRecovery()
        #expect(tooEarly == nil)
        #expect(fence.needsObservation)
        let beforeRefresh = fence.begin(session: "new", command: "0001")
        #expect(beforeRefresh == nil)
        fence.returned(old)
        _ = fence.acceptLifecycle(.taskUpdated(status: "completed", summary: "", turn: "t")) // even a late completion cannot clear the stop
        #expect(!fence.draining)
        #expect(fence.needsObservation)
        let blockedBeforeObservation = fence.begin(session: "new", command: "0001")
        #expect(blockedBeforeObservation == nil)
        try recover(&fence)
        #expect(!fence.needsObservation)
        let newTicket = fence.begin(session: "new", command: "0001")
        let new = try #require(newTicket)
        fence.returned(old)
        fence.stop()
        #expect(fence.draining)
        fence.returned(new)
        #expect(!fence.draining)
    }

    @Test func stopBetweenResultAndReceiptIsUncertain() throws {
        var fence = ActionInterruption()
        fence.rememberTarget(.init(bundleID: "fixture", pid: 42, window: nil))
        _ = fence.acceptLifecycle(.taskStarted(mode: .drive, target: nil, turn: "t"))
        let pending = fence.begin(session: "s", command: "review-1")
        let ticket = try #require(pending)
        fence.returned(ticket)
        fence.stop()
        fence.stop()
        #expect(fence.needsObservation)
        try recover(&fence)
        #expect(!fence.needsObservation)
    }

    @Test func disconnectAfterDeliveredOutcomeStillRequiresRecovery() throws {
        var fence = ActionInterruption()
        _ = fence.acceptLifecycle(.taskStarted(mode: .drive, target: nil, turn: "t"))
        let pending = fence.begin(session: "s", command: "0001")
        let ticket = try #require(pending)
        fence.returned(ticket)
        _ = fence.acceptLifecycle(.taskUpdated(status: "completed", summary: "", turn: "t"))
        fence.stop()
        #expect(fence.needsObservation)
    }

    @Test func idleStopAndSettledTaskDoNotBlock() throws {
        var fence = ActionInterruption()
        fence.stop()
        #expect(!fence.needsObservation)
        _ = fence.acceptLifecycle(.taskStarted(mode: .drive, target: nil, turn: "t"))
        let pending = fence.begin(session: "s", command: "1")
        let ticket = try #require(pending)
        fence.returned(ticket)
        _ = fence.acceptLifecycle(.taskUpdated(status: "completed", summary: "", turn: "t"))
        _ = fence.acceptLifecycle(.taskSettled(turn: "t"))
        _ = fence.acceptLifecycle(.taskReady(turn: "t"))
        fence.stop()
        #expect(!fence.needsObservation)
    }

    @Test func serverRetirementRequiresMatchingSession() throws {
        let wire = #"{"session":"s","type":"task.updated","data":{"task":{"status":"timeout","interrupted_cmd_id":"0001"}}}"#
        #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "old") == nil)
        #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "s") == .interruptedMutation(command: "0001"))
        var fence = ActionInterruption()
        fence.rememberTarget(.init(bundleID: "fixture", pid: 42, window: nil))
        fence.stop(serverReportedChange: true)
        #expect(fence.needsObservation)
        try recover(&fence)
        #expect(!fence.needsObservation)
    }
}
