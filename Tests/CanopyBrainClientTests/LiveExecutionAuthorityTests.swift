import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Live execution revocation")
struct LiveExecutionAuthorityTests {
    @Test func driveNeedsHealthyArmedMonitor() {
        let missing = LiveExecutionAuthority(mode: .drive)
        #expect(!missing.admit(detector: nil))
        #expect(!missing.admit(startMonitor: { nil }))
        let unhealthy = missing.admit { { false } }
        #expect(!unhealthy)
        #expect(!missing.isActive)
        #expect(!missing.commitWrite())

        let detector = HumanTakeoverDetector { _ in }
        #expect(!missing.admit(detector: detector)) // disarmed, never installs a tap
        detector.arm()
        let active = missing.admit { { detector.isArmed } }
        #expect(active)
        detector.disarm()
        #expect(!missing.commitWrite())
        detector.arm()
        #expect(!missing.isActive)
        let readmitted = missing.admit { { true } }
        #expect(!readmitted)
        let background = LiveExecutionAuthority(mode: .background)
        #expect(background.admit(detector: nil))
        #expect(background.isActive)
    }

    @Test(arguments: [false, true])
    func commandSettlementUsesActualCommitBoundary(committed: Bool) throws {
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let revision = try #require(gate.activeRevision)
        let expiry = Date().timeIntervalSince1970 + 60
        #expect(!gate.beginCommand(revision: revision, expiresAt: expiry - 120))
        try #require(gate.beginCommand(revision: revision, expiresAt: expiry))
        #expect(!gate.beginCommand(revision: revision, expiresAt: expiry))
        if committed { try #require(gate.commitWrite()) }
        gate.revoke()
        #expect(!gate.commitWrite())
        let result = gate.endCommand(.refused("Stopped", refresh: true))
        #expect(result.dispatchCertainty == (committed ? .possiblySent : .notSent))
        #expect(result.retryable == !committed)
        #expect(gate.hasUnresolvedWrite == committed)
    }

    @Test func correctionPauseKeepsOnlyAudioAndNeverReopensTheOldWriter() throws {
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let revision = try #require(gate.activeRevision)
        let expiry = Date().timeIntervalSince1970 + 60
        gate.received(.taskPausing)
        gate.finishInterruption()
        #expect(gate.allowsLiveAudio)
        #expect(!gate.consume { true })
        #expect(!gate.beginCommand(revision: revision, expiresAt: expiry))
        #expect(!gate.commitWrite())
        gate.revoke()
        gate.received(.taskPausing) // A late packet cannot reopen the microphone after Stop.
        #expect(!gate.allowsLiveAudio)
    }

    @Test func correctionCannotResumePreviousCommandAfterFenceLifts() throws {
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let revision = try #require(gate.activeRevision)
        let expiry = Date().timeIntervalSince1970 + 60
        try #require(gate.beginCommand(revision: revision, expiresAt: expiry))
        gate.received(.taskUpdated(status: "stopped", summary: "Interrupted"))
        gate.finishInterruption()
        #expect(gate.isActive)
        #expect(!gate.commitWrite())
        #expect(gate.endCommand(.failure("Expired command")).dispatchCertainty == .notSent)
        let current = try #require(gate.activeRevision)
        #expect(current != revision)
        try #require(gate.beginCommand(revision: current, expiresAt: expiry))
        try #require(gate.commitWrite())
        #expect(gate.endCommand(.success("Observed effect")).verified)
        #expect(!gate.hasUnresolvedWrite)
    }

    @Test @MainActor func disconnectAfterSealCannotSettleInterruptedEdit() throws {
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let revision = try #require(gate.activeRevision)
        try #require(gate.commitWrite())
        gate.received(.taskUpdated(status: "stopped", summary: "Interrupted"))
        try #require(gate.sealInterruptedEdit(revision: revision))
        var settlements = 0
        gate.onInterruptedEditConfirmation {
            settlements += 1
            return true
        }
        gate.received(.disconnected)
        #expect(!gate.confirmInterruptedEdit(revision: revision))
        #expect(settlements == 0)
        #expect(gate.hasUnresolvedWrite)
    }

    @Test func connectionRejectsDriveBeforeOpeningSocket() async {
        let gate = LiveExecutionAuthority(mode: .drive)
        let connection = BrainConnection(authority: gate)
        do {
            try await connection.connect(mode: .drive, driveConsent: true)
            Issue.record("Drive connected without a monitor")
        } catch BrainProtocolError.invalidEnvelope(let message) {
            #expect(message.contains("input monitor"))
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
        #expect(await connection.state == .disconnected)
    }

    enum Interruption: CaseIterable, Sendable { case stop, takeover, disconnect, correction }
    enum Phase: CaseIterable, Sendable { case planning, approval, preCommit, readback }

    @Test(arguments: Interruption.allCases, Phase.allCases)
    @MainActor func blockedAXRead(interruption: Interruption, phase: Phase) throws {
        guard case .execute(let action) = BrainServerEvent.parse(jsonString: DesktopActionTests().envelope) else {
            Issue.record("Signed action fixture missing")
            return
        }
        var durations: [Duration] = []
        var grants = 0, lateGrants = 0, committed = 0, lateWrites = 0, unresolved = 0
        for iteration in 0..<100 {
            let gate = LiveExecutionAuthority(mode: .drive)
            let detector = HumanTakeoverDetector(revoking: gate)
            detector.arm()
            let admitted = gate.admit { { detector.isArmed } }
            try #require(admitted)
            let turn = try #require(gate.activeRevision)
            func authorize() -> Bool {
                // Use a fresh replay cache on every attempt so replay protection
                // cannot mask a missing revocation check.
                var permits = LocalPermitGuard()
                return permits.authorize(action, ownerToken: "token", sessionID: "ss",
                                         bundleID: "com.apple.TextEdit", now: 1995, authority: gate)
            }
            if phase == .approval { detector.setReviewWindow(42) }
            if phase == .preCommit || phase == .readback {
                if authorize() { grants += 1 }
            }
            if phase == .readback && gate.commitWrite() { committed += 1 }

            // Hold the main actor synchronously as an AX read would. The reader
            // and event tap must finish revocation before this barrier can open.
            let delivered = DispatchSemaphore(value: 0)
            let start = ContinuousClock.now
            DispatchQueue.global(qos: iteration.isMultiple(of: 2) ? .userInitiated : .default).async {
                switch interruption {
                case .stop:
                    gate.revoke()
                case .takeover:
                    if iteration.isMultiple(of: 2) {
                        detector.observeMouseClick(at: .zero)
                    } else {
                        detector.observeKeyDown(keyCode: 0)
                    }
                case .disconnect:
                    gate.received(.disconnected)
                case .correction:
                    gate.received(.taskUpdated(status: "stopped", summary: "Interrupted"))
                }
                delivered.signal()
            }
            let result = delivered.wait(timeout: .now() + 1)
            durations.append(start.duration(to: .now))
            try #require(result == .success)
            #expect(!gate.isActive)
            if authorize() { lateGrants += 1 }
            if gate.commitWrite() { lateWrites += 1 }
            gate.verified() // late evidence cannot resume the interrupted task
            if gate.hasUnresolvedWrite { unresolved += 1 }
            gate.finishInterruption()
            #expect(gate.activeRevision != turn)
            #expect(gate.isActive == (interruption == .correction && phase != .readback))
        }
        #expect(durations.sorted()[94] <= .milliseconds(100))
        #expect(grants == (phase == .preCommit || phase == .readback ? 100 : 0))
        #expect(committed == (phase == .readback ? 100 : 0))
        #expect(unresolved == committed)
        #expect(lateGrants == 0)
        #expect(lateWrites == 0)
    }
}
