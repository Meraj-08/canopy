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
        let stale = admission.release(old, taskStarted: false)
        #expect(!stale)
        let event = try #require(reply(current))
        guard case .undoBusy(let id) = event else {
            Issue.record("An informational status cannot release a pending Undo")
            return
        }
        let released = admission.release(id, taskStarted: false)
        #expect(released)
        let duplicate = admission.release(id, taskStarted: false)
        #expect(!duplicate)
    }

    @Test func busyCannotReleaseAWorkerOrReopenSettledAdmission() {
        var admission = UndoAdmission()
        let pending = admission.begin()
        let during = admission.release(pending, taskStarted: true)
        #expect(!during)
        let late = admission.release(pending, taskStarted: false)
        #expect(!late)
        let accepted = admission.begin()
        admission.clear() // Task started or session stopped.
        let stale = admission.release(accepted, taskStarted: false)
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
}
