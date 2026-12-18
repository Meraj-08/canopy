import Testing
@testable import CanopyBrainClient

struct ActionInterruptionTests {
    @Test func stopBeforeNativeReturnsRequiresDrainThenObservation() throws {
        var fence = ActionInterruption()
        let oldTicket = fence.begin(session: "old", command: "0001")
        let old = try #require(oldTicket)
        fence.stop()
        #expect(fence.draining)
        let duringDrain = fence.allowRequestAfterObservation()
        #expect(!duringDrain)
        let beforeRefresh = fence.begin(session: "new", command: "0001")
        #expect(beforeRefresh == nil)
        fence.returned(old)
        fence.receivedTaskOutcome() // even a late completion cannot clear the stop
        #expect(!fence.draining)
        #expect(fence.needsObservation)
        let blockedBeforeObservation = fence.begin(session: "new", command: "0001")
        #expect(blockedBeforeObservation == nil)
        let refreshOnly = fence.allowRequestAfterObservation()
        #expect(!refreshOnly)
        let explicitRequest = fence.allowRequestAfterObservation()
        #expect(explicitRequest)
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
        let pending = fence.begin(session: "s", command: "review-1")
        let ticket = try #require(pending)
        fence.returned(ticket)
        fence.stop()
        fence.stop()
        #expect(fence.needsObservation)
        let afterDoubleStop = fence.allowRequestAfterObservation()
        #expect(!afterDoubleStop)
    }

    @Test func idleStopAndSettledTaskDoNotBlock() throws {
        var fence = ActionInterruption()
        fence.stop()
        #expect(!fence.needsObservation)
        let pending = fence.begin(session: "s", command: "1")
        let ticket = try #require(pending)
        fence.returned(ticket)
        fence.receivedTaskOutcome()
        fence.stop()
        let settled = fence.allowRequestAfterObservation()
        #expect(settled)
    }

    @Test func serverRetirementRequiresMatchingSession() {
        let wire = #"{"session":"s","type":"task.updated","data":{"task":{"status":"timeout","interrupted_cmd_id":"0001"}}}"#
        #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "old") == nil)
        #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "s") == .interruptedMutation(command: "0001"))
        var fence = ActionInterruption()
        fence.stop(serverReportedChange: true)
        let afterTimeout = fence.allowRequestAfterObservation()
        #expect(!afterTimeout)
    }
}
