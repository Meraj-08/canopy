import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct InterruptedEditTests {
    enum Timing: CaseIterable { case afterSetter, duringObservation, remoteStop }
    enum Target: CaseIterable { case same, staleEcho, changedAfterReceipt, wrongWindow, wrongScope, wrongEditor, changedText, missing, disconnected }

    @Test(arguments: Timing.allCases, Target.allCases)
    func stoppedBetweenEditAndReceipt(_ timing: Timing, _ target: Target) async throws {
        let envelope = DesktopActionTests().envelope.replacingOccurrences(of: "2000.25", with: "4102444800")
        guard case .execute(let action) = BrainServerEvent.parse(jsonString: envelope) else {
            Issue.record("Missing edit fixture")
            return
        }
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let turn = try #require(gate.activeRevision)
        let scope = UUID()
        let app = "com.apple.TextEdit"
        func field(_ ref: Int) -> AXElementSnapshot {
            .init(ref: ref, role: "AXTextArea", label: "Draft", frame: [0, 0, 20, 10], focused: true)
        }
        var writes = 0
        var text = ""
        var pending: InterruptedEdit?
        let stop = BrainServerEvent.taskUpdated(status: "stopped", summary: "Interrupted")
        let result = await AXDesktopEffect.apply(action, authority: gate, evidence: "AX selection replacement matched",
            current: { gate.isActive }, ready: { true }, write: {
                text = "private fixture"
                writes += 1
                if timing != .duringObservation { gate.received(stop) }
                pending = InterruptedEdit(action: action, revision: turn, scope: scope, editor: field(1)) {
                    guard target != .missing, text == "private fixture" else { return nil }
                    return (DesktopObservation(bundleID: app, elements: [field(target == .wrongEditor ? 2 : 1)],
                                               scopeID: target == .wrongScope ? UUID() : scope),
                            CaptureGrantBinding(captureGeneration: 3, windowID: target == .wrongWindow ? 9 : nil))
                }
                return true
            }, readback: { text == "private fixture" })
        if timing == .duringObservation {
            try #require(result.verified)
            gate.verified()
            gate.received(stop)
        } else {
            #expect(!result.verified)
        }
        if timing == .remoteStop { gate.received(.voiceStopped(message: "Stopped")) }
        if target == .disconnected { gate.received(.disconnected) }
        if target == .changedText { text = "changed" }
        #expect(!gate.commitWrite())
        let edit = try #require(pending)
        #expect(edit.receipt(command: "wrong", session: "ss", authority: gate) == nil)
        #expect(edit.receipt(command: "c", session: "other", authority: gate) == nil)
        let receipt = edit.receipt(command: "c", session: "ss", authority: gate)
        if [.same, .staleEcho, .changedAfterReceipt].contains(target) {
            let data = try #require(receipt).wire
            #expect(NSDictionary(dictionary: data).isEqual(to: [
                "cmd_id": "c", "target_app": app, "scope_id": scope.uuidString,
                "editor_ref": 1, "verified": true
            ]))
            var ack = data
            if target == .staleEcho { ack["scope_id"] = UUID().uuidString }
            if target == .changedAfterReceipt { text = "changed" }
            let wire = try JSONSerialization.data(withJSONObject: [
                "type": "action.readback.ack", "session": "ss", "data": ack
            ])
            let json = String(decoding: wire, as: UTF8.self)
            #expect(BrainServerEvent.parse(jsonString: json, expectedSession: "other") == nil)
            guard case .editReadbackAcknowledged(let echo) = BrainServerEvent.parse(jsonString: json, expectedSession: "ss")
            else { Issue.record("Missing acknowledgement"); return }
            let confirmed = edit.confirm(echo, session: "ss")
            #expect(confirmed == (target == .same ? "c" : nil))
            #expect(gate.hasUnresolvedWrite == (target != .same))
            #expect(edit.confirm(echo, session: "ss") == nil)
        } else {
            #expect(receipt == nil)
        }
        #expect(edit.receipt(command: "c", session: "ss", authority: gate) == nil)
        gate.finishInterruption()
        #expect(!gate.isActive)
        #expect(!gate.commitWrite())
        #expect(writes == 1)
    }
}
