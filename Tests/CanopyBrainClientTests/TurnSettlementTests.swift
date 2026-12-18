import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct TurnSettlementTests {
    @Test func admissionAndTargetStayLockedAfterOutcome() throws {
        var state = ActionInterruption()
        state.rememberTarget(.init(bundleID: "original", pid: 42, window: nil))
        _ = state.acceptLifecycle(.taskStarted(mode: .drive, target: nil, turn: "t"))
        let pending = state.begin(session: "s", command: "0001")
        state.returned(try #require(pending))
        _ = state.acceptLifecycle(.taskUpdated(status: "completed", summary: "", turn: "t"))
        let replacement = state.acceptLifecycle(.taskStarted(mode: .drive, target: nil, turn: "next"))
        #expect(!replacement)
        let voice = state.acceptLifecycle(.voiceObservation(requestID: "next"))
        #expect(!voice)
        #expect(!state.permitsRequest)
        #expect(!state.permitsUndo)
        let recovery = state.beginRecovery()
        #expect(recovery == nil)
        state.rememberTarget(.init(bundleID: "wrong", pid: 43, window: nil))
        #expect(state.recoveryTarget?.bundleID == "original")
        #expect(!state.permitsLocalWorkflow(agentRunning: false, liveEnabled: false))
        let next = state.begin(session: "s", command: "0002")
        #expect(next == nil)
    }

    @Test func unrelatedBudgetCannotClearEvidence() throws {
        var state = ActionInterruption()
        _ = state.acceptLifecycle(.taskStarted(mode: .drive, target: nil, turn: "t"))
        let pending = state.begin(session: "s", command: "0001")
        state.returned(try #require(pending))
        _ = state.acceptLifecycle(.taskUpdated(status: "completed", summary: "", turn: "t"))
        let wire = #"{"session":"s","type":"budget.report","data":{"calls":1,"input_tokens":1,"output_tokens":1,"spent_usd":0,"max_usd":5,"remaining_usd":5}}"#
        for type in ["budget.report", "budget.update"] {
            let message = wire.replacingOccurrences(of: "budget.report", with: type)
            let event = try #require(BrainServerEvent.parse(jsonString: message, expectedSession: "s"))
            _ = state.acceptLifecycle(event)
            #expect(state.settlingTurn == "t")
            #expect(!state.permitsUndo)
        }
        state.stop()
        #expect(state.needsObservation)
    }
    @Test func delayedVoiceOutcomeCannotDismissAnotherReview() throws {
        var slot = NativeActionSlot()
        var state = ActionInterruption()
        let prior = String(repeating: "a", count: 32)
        let query = #"{"type":"ax.query","session":"s","data":{"purpose":"voice","request_id":"\#(prior)"}}"#
        let old = #"{"type":"task.updated","session":"s","data":{"turn_id":"\#(prior)","task":{"status":"stopped"}}}"#
        let settled = #"{"type":"task.settled","session":"s","data":{"turn_id":"\#(prior)"}}"#
        let next = #"{"type":"task.started","session":"s","data":{"turn_id":"new","mode":"drive"}}"#
        func receive(_ wire: String) throws -> Bool {
            let event = slot.receive(wire, sessionID: "s")
            return state.acceptLifecycle(try #require(event))
        }
        for wire in [query, old, settled, settled.replacingOccurrences(of: "task.settled", with: "task.ready"), next] {
            let accepted = try receive(wire)
            #expect(accepted)
        }
        state.rememberTarget(.init(bundleID: "new", pid: 7, window: nil))
        let pending = state.begin(session: "s", command: "0002")
        state.returned(try #require(pending))
        var dismissals = 0
        for wire in [old, settled, old.replacingOccurrences(of: "turn_id", with: "missing")] {
            if try receive(wire) { dismissals += 1 }
        }
        #expect(dismissals == 0)
        #expect(state.settlingTurn == nil)
        #expect(!state.permitsUndo)
        state.stop()
        #expect(state.needsObservation)
        #expect(state.recoveryTarget?.bundleID == "new")
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_TURNS"] != nil))
    func replaySignedServerTurnsAcrossSettlement() throws {
        let path = try #require(ProcessInfo.processInfo.environment["CANOPY_TEST_TURNS"])
        let lines = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
        try #require(lines.count == 12)
        let first = try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any]
        let session = try #require(first?["session"] as? String)
        var slot = NativeActionSlot()
        var state = ActionInterruption()
        var permits = LocalPermitGuard()
        func event(_ index: Int) throws -> BrainServerEvent {
            let frame = slot.receive(lines[index], sessionID: session)
            return try #require(frame)
        }
        for offset in [0, 6] {
            let started = state.acceptLifecycle(try event(offset))
            #expect(started)
            guard case .execute(let action) = try event(offset + 1) else {
                Issue.record("Expected a signed action")
                return
            }
            #expect(action.args.position == (offset == 0 ? "left" : "undo"))
            let token = try #require(action.permit)
            let verified = permits.authorize(action, ownerToken: "test-owner", sessionID: session,
                                             bundleID: "com.apple.TextEdit", now: token.issuedAt)
            #expect(verified)
            let pending = state.begin(session: session, command: action.id)
            state.returned(try #require(pending))
            if offset == 6 {
                let stale = state.acceptLifecycle(try event(2))
                #expect(!stale)
            }
            let outcome = state.acceptLifecycle(try event(offset + 2))
            #expect(outcome)
            _ = state.acceptLifecycle(try event(offset + 3))
            if offset == 6 {
                let stale = state.acceptLifecycle(try event(4))
                #expect(!stale)
            }
            #expect(!state.permitsUndo)
            let settled = state.acceptLifecycle(try event(offset + 4))
            #expect(settled)
            #expect(!state.permitsUndo)
            if offset == 6 {
                let stale = state.acceptLifecycle(try event(5))
                #expect(!stale)
            }
            let committed = state.acceptLifecycle(try event(offset + 5))
            #expect(committed)
            #expect(state.permitsUndo)
        }
    }

    @Test func wrongIdentityDoesNotTraverseControls() {
        let window = AXUIElementCreateApplication(getpid())
        let other = AXUIElementCreateSystemWide()
        let target = RecoveryTarget(bundleID: "app", pid: 42, window: window)
        var reads = 0
        func observe(_ bundle: String, _ pid: pid_t, _ win: AXUIElement, _ active: Bool) {
            _ = target.inspect(bundle: bundle, pid: pid, window: win, mode: .drive, active: active) {
                reads += 1
                return nil
            }
        }
        observe("other", 42, window, true)
        observe("app", 43, window, true)
        observe("app", 42, other, true)
        observe("app", 42, window, false)
        #expect(reads == 0)
        observe("app", 42, window, true)
        #expect(reads == 1)
    }

    @Test func suspendedSendCannotPublishSuccessAfterRetirement() async throws {
        let conn = BrainConnection()
        let (started, signal) = AsyncStream<CheckedContinuation<Void, Never>>.makeStream()
        let (cancelled, result) = AsyncStream<Bool>.makeStream()
        let pending = Task {
            try await conn.deliver {
                await withCheckedContinuation { signal.yield($0) }
                result.yield(Task.isCancelled)
                // Simulate a transport returning success despite cancellation.
            }
        }
        var iterator = started.makeAsyncIterator()
        let resume = await iterator.next()
        await conn.stopAndDisconnect()
        await conn.stopAndDisconnect()
        resume?.resume()
        var observed = cancelled.makeAsyncIterator()
        let wasCancelled = await observed.next()
        #expect(wasCancelled == true)
        await #expect(throws: CancellationError.self) { try await pending.value }
        await #expect(throws: CancellationError.self) {
            try await conn.deliver { Issue.record("Unexpected follow-up send") }
        }
    }
}
