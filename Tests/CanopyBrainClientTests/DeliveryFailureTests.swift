import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct DeliveryFailureTests {
    @Test func recoveryRequiresBothSendAndMatchingAcceptance() throws {
        for ackFirst in [true, false] {
            var state = ActionInterruption()
            state.rememberTarget(.init(bundleID: "original", pid: 42, window: nil))
            state.stop(serverReportedChange: true)
            let request = state.beginRecovery()
            let id = try #require(request)
            let wire = #"{"session":"s","type":"ax.recovered","data":{"recovery_id":"\#(id)","active_app":"original"}}"#
            #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "old") == nil)
            #expect(BrainServerEvent.parse(jsonString: wire, expectedSession: "s") == .recoveryAccepted(id: id, bundle: "original"))
            let stale = state.recoveryProgress(id: "stale", acceptedBundle: "original")
            let wrong = state.recoveryProgress(id: id, acceptedBundle: "wrong")
            #expect(!stale && !wrong)
            let first = state.recoveryProgress(id: id, acceptedBundle: ackFirst ? "original" : nil)
            #expect(!first && state.needsObservation && !state.permitsRequest)
            let second = state.recoveryProgress(id: id, acceptedBundle: ackFirst ? nil : "original")
            #expect(second && !state.needsObservation && state.permitsUndo)
        }
    }

    @Test func disconnectAfterAcceptanceBeforeSendReturnKeepsTarget() throws {
        var state = ActionInterruption()
        state.rememberTarget(.init(bundleID: "original", pid: 42, window: nil))
        state.stop(serverReportedChange: true)
        let request = state.beginRecovery()
        let id = try #require(request)
        _ = state.recoveryProgress(id: id, acceptedBundle: "original")
        state.stop()
        let late = state.recoveryProgress(id: id)
        #expect(!late && state.needsObservation && state.recoveryTarget?.pid == 42)
    }

    @Test func provisionalSettlementCannotAdmitReplacement() throws {
        var state = ActionInterruption()
        _ = state.acceptLifecycle(.taskStarted(mode: .drive, target: nil, turn: "a"))
        _ = state.acceptLifecycle(.taskUpdated(status: "completed", summary: "", turn: "a"))
        let early = state.acceptLifecycle(.taskReady(turn: "a"))
        #expect(!early)
        _ = state.acceptLifecycle(.taskSettled(turn: "a"))
        let next = state.acceptLifecycle(.taskStarted(mode: .drive, target: nil, turn: "b"))
        let ticket = state.begin(session: "s", command: "0002")
        #expect(!next && ticket == nil && !state.permitsUndo)
        let committed = state.acceptLifecycle(.taskReady(turn: "a"))
        #expect(committed && state.permitsUndo)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_FAILURE"] != nil))
    func deliveredThenFailedKeepsRecovery() throws {
        let path = try #require(ProcessInfo.processInfo.environment["CANOPY_TEST_FAILURE"])
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
        try #require(lines.count == 5)
        let first = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        let session = try #require(first?["session"] as? String)
        var slot = NativeActionSlot()
        var state = ActionInterruption()
        for line in lines {
            let parsed = slot.receive(line, sessionID: session)
            let event = try #require(parsed)
            let accepted = state.acceptLifecycle(event)
            #expect(accepted)
            if case .execute(let action) = event {
                state.rememberTarget(.init(bundleID: "original", pid: 42, window: nil))
                let ticket = state.begin(session: session, command: action.id)
                state.returned(try #require(ticket))
            }
        }
        #expect(!state.permitsUndo)
        #expect(!state.permitsRequest)
        #expect(!state.permitsLocalWorkflow(agentRunning: false, liveEnabled: false))
        #expect(state.recoveryTarget?.bundleID == "original")
        state.stop()
        #expect(state.needsObservation)
        #expect(state.recoveryTarget?.pid == 42)
    }
}
