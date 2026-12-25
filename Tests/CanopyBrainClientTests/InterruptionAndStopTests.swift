import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Interruption, takeover, and Stop timing")
@MainActor
struct InterruptionAndStopTests {
    private var tempDirectory: URL {
        URL.temporaryDirectory.appending(path: "canopy-interrupt-\(UUID().uuidString)")
    }

    @Test func interruptBeforeApprovalNeverCommitsOrMarksUnresolved() throws {
        let dir = tempDirectory
        defer { try? FileManager.default.removeItem(at: dir) }
        let broker = try ExecutionBroker(directory: dir)
        let gate = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: gate)
        detector.arm()
        try #require(gate.admit { { detector.isArmed } })
        let revision = try #require(gate.activeRevision)

        guard case .accepted(let grant) = try broker.admit(caller: "local", request: "r1", body: "write before approval") else {
            Issue.record("Expected initial grant")
            return
        }
        try broker.consume(grant, command: "cmd-before-approval", body: Data("type:hello".utf8))
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))

        // Open approval review and interrupt before the user clicks Allow.
        let reviewID = detector.openReview(window: 77, overlay: nil)
        gate.recordStopRequested()
        detector.observeKeyDown(keyCode: 53, nowMs: 100)
        detector.observeKeyDown(keyCode: 53, nowMs: 200)
        detector.cancelReview(reviewID)

        // Late commit after interruption before approval must be refused.
        #expect(!gate.commitWrite())
        let settled = gate.endCommand(.refused("Stopped before approval"))
        #expect(!settled.verified)
        #expect(settled.dispatchCertainty == .notSent)
        #expect(!gate.hasUnresolvedWrite)

        broker.returned(grant, result: settled)
        broker.finish(grant, stopped: true)
        #expect(broker.status(caller: "local", id: grant.id)?.state == .stopped)
        #expect(broker.unresolved.isEmpty)
        #expect(broker.goalAdmissionStatus(available: true) == "available")

        let timing = gate.stopTimingSnapshot()
        let ackMs = try #require(timing.ackLatencyMs)
        #expect(ackMs >= 0 && ackMs < 100.0)
        #expect(timing.postStopWrites == 0)
        #expect(timing.lastInputAfterStopMs == nil)
    }

    @Test func interruptDuringDeliveryMarksUnresolvedAndBlocksAutomaticRetry() throws {
        let dir = tempDirectory
        defer { try? FileManager.default.removeItem(at: dir) }
        let broker = try ExecutionBroker(directory: dir)
        let gate = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: gate)
        detector.arm()
        try #require(gate.admit { { detector.isArmed } })
        let revision = try #require(gate.activeRevision)

        guard case .accepted(let grant) = try broker.admit(caller: "local", request: "r2", body: "write during delivery") else {
            Issue.record("Expected grant")
            return
        }
        let action = try JSONDecoder().decode(DesktopAction.self, from:
            Data(#"{"cmd_id":"cmd-delivery","kind":"type","args":{"text":"hello"}}"#.utf8))
        try broker.consumeDesktopAction(grant, action: action, sessionID: "s1", sourceBundle: "com.apple.TextEdit")
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))

        // Cross the write linearization point, then interrupt while OS delivery is in flight.
        try #require(gate.commitWrite())
        gate.recordStopRequested()
        detector.observeMouseClick(at: CGPoint(x: 10, y: 10))

        // Any subsequent write commit after Stop must fail closed.
        #expect(!gate.commitWrite())
        let settled = gate.endCommand(.success("Claimed success after stop"))
        #expect(!settled.verified)
        #expect(settled.dispatchCertainty == .possiblySent)
        #expect(gate.hasUnresolvedWrite)

        broker.returned(grant, result: settled)
        broker.finish(grant, stopped: true)
        #expect(broker.status(caller: "local", id: grant.id)?.state == .unresolved)
        #expect(broker.goalAdmissionStatus(available: true) == "unavailable")
        #expect(throws: ExecutionBroker.Failure.unavailable) {
            try broker.admit(caller: "local", request: "r2-retry", body: "write during delivery")
        }

        let timing = gate.stopTimingSnapshot()
        let ackMs = try #require(timing.ackLatencyMs)
        #expect(ackMs >= 0 && ackMs < 100.0)
        #expect(timing.postStopWrites == 0)
        #expect(timing.lastInputAfterStopMs == nil)
    }

    @Test func lostReplyAndInconsistentResultNeverSettleOrRepeatWrite() throws {
        let dir = tempDirectory
        defer { try? FileManager.default.removeItem(at: dir) }
        let grantID: UUID
        do {
            let broker = try ExecutionBroker(directory: dir)
            let gate = LiveExecutionAuthority(mode: .background)
            try #require(gate.admit(detector: nil))
            let revision = try #require(gate.activeRevision)

            guard case .accepted(let grant) = try broker.admit(caller: "local", request: "r3", body: "lost reply write") else {
                Issue.record("Expected grant")
                return
            }
            grantID = grant.id
            try broker.consume(grant, command: "cmd-lost-reply", body: Data("type:payload".utf8))
            try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
            try #require(gate.commitWrite())

            // Stop arrives and the native reply is lost (never delivered).
            gate.recordStopRequested()
            gate.revoke()
            broker.finish(grant, stopped: true)

            // Broker stays busy/draining and refuses any new write while the reply is missing.
            #expect(!gate.commitWrite())
            #expect(throws: ExecutionBroker.Failure.busy) {
                try broker.admit(caller: "local", request: "r3-retry", body: "lost reply write")
            }

            let timing = gate.stopTimingSnapshot()
            let ackMs = try #require(timing.ackLatencyMs)
            #expect(ackMs >= 0 && ackMs < 100.0)
            #expect(timing.postStopWrites == 0)
            #expect(timing.lastInputAfterStopMs == nil)
        }

        // After restart, the missing reply becomes .unresolved and still blocks new writes.
        let restarted = try ExecutionBroker(directory: dir)
        #expect(restarted.status(caller: "local", id: grantID)?.state == .unresolved)
        #expect(restarted.goalAdmissionStatus(available: true) == "unavailable")
        #expect(throws: ExecutionBroker.Failure.unavailable) {
            try restarted.admit(caller: "local", request: "r3-after-restart", body: "new write")
        }
    }

    @Test func inconsistentVerifiedPossiblySentResultStaysUnresolvedInBroker() throws {
        let dir = tempDirectory
        defer { try? FileManager.default.removeItem(at: dir) }
        let broker = try ExecutionBroker(directory: dir)
        guard case .accepted(let grant) = try broker.admit(caller: "local", request: "r4", body: "inconsistent reply") else {
            Issue.record("Expected grant")
            return
        }
        try broker.consume(grant, command: "cmd-inconsistent", body: Data("type:abc".utf8))
        let forged = DesktopResult(
            ok: true,
            verified: true,
            message: "Verified",
            evidence: "Claimed",
            retryable: false,
            dispatchCertainty: .possiblySent
        )
        broker.returned(grant, result: forged)
        broker.finish(grant, stopped: true)
        #expect(broker.status(caller: "local", id: grant.id)?.state == .unresolved)
        #expect(broker.goalAdmissionStatus(available: true) == "unavailable")
    }

    @Test func stopAckLatencyStaysUnder100MsWithZeroPostStopWrites() throws {
        var latenciesMs: [Double] = []
        for _ in 0..<50 {
            let gate = LiveExecutionAuthority(mode: .drive)
            let detector = HumanTakeoverDetector(revoking: gate)
            detector.arm()
            try #require(gate.admit { { detector.isArmed } })
            let revision = try #require(gate.activeRevision)
            try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
            try #require(gate.commitWrite())

            gate.recordStopRequested()
            gate.revoke()
            #expect(!gate.commitWrite())
            let timing = gate.stopTimingSnapshot()
            let ackMs = try #require(timing.ackLatencyMs)
            #expect(timing.postStopWrites == 0)
            #expect(timing.lastInputAfterStopMs == nil)
            latenciesMs.append(ackMs)
        }
        let sorted = latenciesMs.sorted()
        let p95 = sorted[Int(Double(sorted.count - 1) * 0.95)]
        #expect(p95 < 100.0)
    }
}
