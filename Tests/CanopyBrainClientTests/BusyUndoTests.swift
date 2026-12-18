import Testing
@testable import CanopyBrainClient

struct BusyUndoTests {
    private func reply(_ id: String, session: String = "s") -> BrainServerEvent? {
        let wire = #"{"session":"s","type":"undo.result","data":{"ok":false,"status":"busy","request_id":"\#(id)"}}"#
        return BrainServerEvent.parse(jsonString: wire, expectedSession: session)
    }

    @Test func onlyMatchingRejectionReleasesPendingUndoOnce() throws {
        var admission = UndoAdmission()
        let old = admission.begin()
        admission.clear() // Previous task reached its terminal receipt.
        let current = admission.begin()
        #expect(reply(current, session: "other") == nil)
        #expect(reply("") == nil)
        let missing = #"{"session":"s","type":"undo.result","data":{"status":"busy"}}"#
        #expect(BrainServerEvent.parse(jsonString: missing, expectedSession: "s") == nil)
        let stale = admission.release(old)
        #expect(!stale)
        let event = try #require(reply(current))
        guard case .undoBusy(let id) = event else {
            Issue.record("An informational status cannot release a pending Undo")
            return
        }
        let released = admission.release(id)
        #expect(released)
        let duplicate = admission.release(id)
        #expect(!duplicate)
    }

    @Test func busyCannotReleaseAWorkerOrReopenSettledAdmission() {
        var admission = UndoAdmission()
        let pending = admission.begin()
        let started = admission.started("other-worker")
        #expect(started)
        let during = admission.release(pending)
        #expect(!during)
        #expect(admission.taskStarted)
        let finished = admission.accept(.taskUpdated(status: "completed", summary: "", requestID: "other-worker"))
        #expect(finished)
        let late = admission.release(pending)
        #expect(!late)
        let accepted = admission.begin()
        admission.clear() // Task started or session stopped.
        let stale = admission.release(accepted)
        #expect(!stale)
    }

    @Test func retirementTakesPrecedenceOverBusy() {
        let wire = #"{"session":"s","type":"undo.result","data":{"status":"busy","interrupted_cmd_id":"0002","request_id":"xyz"}}"#
        var slot = NativeActionSlot()
        let event = slot.receive(wire, sessionID: "s")
        #expect(event == .interruptedMutation(command: "0002"))
        let late = slot.begin { .success("Unexpected admission") }
        #expect(late == nil)
    }

    @Test func staleRequestIDCannotSuppressRetirement() throws {
        var state = UndoAdmission()
        let undo = state.begin()
        let start = #"{"session":"s","type":"task.started","data":{"mode":"drive","request_id":"\#(undo)"}}"#
        guard case .taskStarted(.drive, _, let id) = BrainServerEvent.parse(jsonString: start, expectedSession: "s") else {
            Issue.record("Missing task start")
            return
        }
        #expect(id == undo)
        let started = state.started(id)
        #expect(started)
        let wire = #"{"session":"s","type":"task.updated","data":{"request_id":"old","task":{"interrupted_cmd_id":"0003","status":"stopped"}}}"#
        var slot = NativeActionSlot()
        let received = slot.receive(wire, sessionID: "s")
        let event = try #require(received)
        #expect(event == .interruptedMutation(command: "0003"))
        let forwarded = state.accept(event)
        #expect(forwarded)
        let late = slot.begin { .success("Unexpected admission") }
        #expect(late == nil)
    }

    @Test func terminalEventsPreserveOwnership() {
        func receipt(_ request: String) -> BrainServerEvent? {
            let wire = #"{"session":"s","type":"task.updated","data":{"request_id":"\#(request)","task":{"status":"stopped"}}}"#
            return BrainServerEvent.parse(jsonString: wire, expectedSession: "s")
        }
        #expect(receipt("old-voice") != receipt("new-undo"))
    }

    @Test func delayedVoiceTerminalCannotFinishNewWorkerOrPendingUndo() {
        var state = UndoAdmission()
        let prior = BrainServerEvent.taskUpdated(status: "stopped", summary: "", requestID: "old-voice")
        state.observingVoice("old-voice")
        let ended = state.accept(prior)
        #expect(ended && !state.isBusy)
        let undo = state.begin()
        for event in [prior, .error("unrelated"), .taskUpdated(status: "failed", summary: ""),
                      .taskUpdated(status: "completed", summary: "", requestID: undo)] {
            let accepted = state.accept(event)
            #expect(!accepted && state.isBusy && !state.taskStarted)
        }
        let started = state.started(undo)
        #expect(started)
        for event in [prior, .undoBusy(requestID: undo), .error("unrelated")] {
            let accepted = state.accept(event)
            #expect(!accepted && state.taskStarted)
        }
        let finished = state.accept(.taskUpdated(status: "verified", summary: "", requestID: undo))
        #expect(finished && !state.isBusy)
    }

    @Test func lateVoiceReceiptBeforeDeliveryAndBusyAfterGenericError() {
        var state = UndoAdmission()
        state.observingVoice("v")
        let started = state.started("typed")
        #expect(started)
        let stale = state.accept(.taskUpdated(status: "stopped", summary: "", requestID: "v"))
        #expect(!stale && state.taskStarted)
        let undo = state.begin()
        let done = state.accept(.taskUpdated(status: "completed", summary: "", requestID: "typed"))
        #expect(done && state.isBusy && !state.taskStarted)
        let error = state.accept(.error("unexpected observation"))
        #expect(!error && state.isBusy)
        let rejected = state.accept(.undoBusy(requestID: undo))
        #expect(rejected && !state.isBusy)
    }

    @Test func oldBrainCannotStartCorrelatedSession() throws {
        #expect(throws: BrainProtocolError.self) { try BrainConnection.requireRequestIDs(["task.started"]) }
        #expect(throws: BrainProtocolError.self) { try BrainConnection.requireRequestIDs(nil) }
        #expect(throws: BrainProtocolError.self) { try BrainConnection.requireRequestIDs(["task.request_id"]) }
        #expect(throws: BrainProtocolError.self) {
            try BrainConnection.requireRequestIDs(["task.started", "task.request_id"])
        }
        try BrainConnection.requireRequestIDs(["task.started", "task.request_id", "input.text.rejection_id"])
    }
}

extension BusyUndoTests {
    @Test func stoppedBeforeStartReleasesOnlyMatchingUndo() {
        var state = UndoAdmission()
        let id = state.begin()
        let stopped = BrainServerEvent.taskUpdated(status: "stopped", summary: "Interrupted", requestID: id)
        let wrong = state.accept(.taskUpdated(status: "stopped", summary: "", requestID: "other"))
        #expect(!wrong && state.isBusy)
        let ended = state.accept(stopped)
        #expect(ended && !state.isBusy)
        let next = state.begin()
        let duplicate = state.accept(stopped)
        #expect(!duplicate && state.isBusy)
        let released = state.accept(.undoBusy(requestID: next))
        #expect(released)
    }

    @Test func genericErrorDuringTypedAdmission() {
        var state = UndoAdmission()
        let id = state.beginText()
        var running = true
        if state.accept(.error("unrelated observation")) { running = state.isBusy }
        #expect(running && state.isBusy)
        let started = state.started(id)
        #expect(started)
        let late = state.accept(.textRejected(requestID: id, message: "busy"))
        #expect(!late && state.taskStarted)
        let done = state.accept(.taskUpdated(status: "completed", summary: "", requestID: id))
        #expect(done && !state.isBusy)
    }

    @Test func typedRejectionRequiresMatchingIDAndCode() throws {
        var state = UndoAdmission()
        let id = state.beginText()
        func rejection(_ code: String, _ request: String) throws -> BrainServerEvent {
            let wire = #"{"type":"error","session":"s","data":{"code":"\#(code)","request_id":"\#(request)","message":"Rejected"}}"#
            return try #require(BrainServerEvent.parse(jsonString: wire, expectedSession: "s"))
        }
        for event in try [rejection("busy", "stale"), rejection("busy", ""), rejection("bad_frame", id),
                          .undoBusy(requestID: id), .taskUpdated(status: "completed", summary: "", requestID: id)] {
            let accepted = state.accept(event)
            #expect(!accepted && state.isBusy)
        }
        let busy = try rejection("busy", id)
        let released = state.accept(busy)
        #expect(released && !state.isBusy)
        let next = state.beginText()
        let duplicate = state.accept(busy)
        #expect(!duplicate && state.isBusy)
        let inactive = state.accept(try rejection("inactive", next))
        #expect(inactive && !state.isBusy)
    }

    @Test func preStartStopDoesNotSettleConcurrentWorker() {
        var state = UndoAdmission()
        let id = state.begin()
        let started = state.started("other")
        #expect(started)
        let stop = state.accept(.taskUpdated(status: "stopped", summary: "", requestID: id))
        #expect(!stop && state.taskStarted)
        let done = state.accept(.taskUpdated(status: "completed", summary: "", requestID: "other"))
        #expect(done && !state.isBusy)
    }

    @Test func textPreparationAndCancellationRespectOwnership() {
        var state = UndoAdmission()
        let old = state.beginText()
        let local = state.abandonText(old)
        #expect(local && !state.isBusy)
        let id = state.beginText()
        let late = state.abandonText(old)
        #expect(!late && state.isBusy)
        let cancelled = state.accept(.taskUpdated(status: "stopped", summary: "", requestID: id))
        #expect(cancelled && !state.isBusy)
    }
}
