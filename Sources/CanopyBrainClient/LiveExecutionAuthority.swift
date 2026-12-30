import Foundation
import os

/// One connection's native authority. Never hold this lock over AX, AppKit,
/// network I/O or cleanup. A revoked instance cannot be admitted again.
public final class LiveExecutionAuthority: Sendable {
    private struct Command {
        let id: String?
        let revision: UInt64
        let expiresAt: Double
        var committed = false
    }

    /// Snapshot of Stop acknowledgement latency and post-stop input timing.
    public struct StopTimingSnapshot: Sendable, Equatable {
        public let stopRequestedAt: ContinuousClock.Instant?
        public let stopAcknowledgedAt: ContinuousClock.Instant?
        public let lastWriteAt: ContinuousClock.Instant?
        public let postStopWrites: Int

        public var ackLatencyMs: Double? {
            guard let stopRequestedAt, let stopAcknowledgedAt else { return nil }
            let d = stopRequestedAt.duration(to: stopAcknowledgedAt)
            return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        }

        public var lastInputAfterStopMs: Double? {
            guard let stopAcknowledgedAt, let lastWriteAt, lastWriteAt > stopAcknowledgedAt else { return nil }
            let d = stopAcknowledgedAt.duration(to: lastWriteAt)
            return Double(d.components.seconds) * 1000.0 + Double(d.components.attoseconds) / 1e15
        }
    }

    private struct State {
        var admitted = false
        var revoked = false
        var correctionPaused = false
        var interruptions = 0
        var remoteStop = false
        var interruptedEditSealed = false
        var revision: UInt64 = 0
        var active: Bool { admitted && !revoked && interruptions == 0 }
        var monitorHealthy: (@Sendable () -> Bool)?
        var lessonWaiting = false
        var reviewWaiting = false
        var controlsOnly = false
        var takeoverVeto = false
        var replacement: LiveExecutionAuthority?
        var canvasDispatched = false
        var awaitingVoice = false
        var inputAllowed: Bool { active && !awaitingVoice && !controlsOnly && !lessonWaiting && !reviewWaiting }
        var unresolved = false
        var lastWrite: Double?
        var lastWriteMonotonic: ContinuousClock.Instant?
        var stopRequestedAt: ContinuousClock.Instant?
        var stopAcknowledgedAt: ContinuousClock.Instant?
        var postStopWrites = 0
        var command: Command?
        var lastCommandID: String?
        var unwrittenCommand: String?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    @MainActor private var interruptedEditSettlement: (() -> Bool)?
    @MainActor weak var taskReference: NativeTaskReference?
    @MainActor package internal(set) weak var strokePlan: ActiveStrokePlan?
    /// The driver posting this authority's current action. Each action has its own,
    /// so an older one that is still unwinding can never release newer input.
    @MainActor weak var inputDriver: LiveCGEventDriver?
    public let mode: BrainExecutionMode

    public init(mode: BrainExecutionMode) {
        self.mode = mode
    }

    // The transport still needs a healthy monitor during negotiation. Never
    // authorize desktop input, even before the voice route is confirmed.
    package convenience init(mode: BrainExecutionMode, controlsOnly: Bool) {
        self.init(mode: mode)
        state.withLock { $0.controlsOnly = controlsOnly }
    }

    public func admit(detector: HumanTakeoverDetector?) -> Bool {
        admit {
            guard let detector, detector.isArmed, detector.startLiveMonitor() else { return nil }
            return { detector.isArmed && detector.isMonitoring }
        }
    }

    func admit(startMonitor: () -> (@Sendable () -> Bool)?) -> Bool {
        let health = mode == .drive || mode == .background ? startMonitor() : nil
        guard mode != .drive || health?() == true else { return false }
        return state.withLock {
            guard !$0.admitted, !$0.revoked else { return false }
            $0.monitorHealthy = health
            $0.admitted = true
            return true
        }
    }

    public func recordStopRequested(at instant: ContinuousClock.Instant = .now) {
        state.withLock {
            if $0.stopRequestedAt == nil { $0.stopRequestedAt = instant }
        }
    }

    public func stopTimingSnapshot() -> StopTimingSnapshot {
        state.withLock {
            StopTimingSnapshot(
                stopRequestedAt: $0.stopRequestedAt,
                stopAcknowledgedAt: $0.stopAcknowledgedAt,
                lastWriteAt: $0.lastWriteMonotonic,
                postStopWrites: $0.postStopWrites
            )
        }
    }

    public func revoke() { revoke(keepingCorrectionAudio: false) }

    package func pauseForCorrection() { revoke(keepingCorrectionAudio: true) }

    private func revoke(keepingCorrectionAudio: Bool) {
        markRevoked(keepingCorrectionAudio: keepingCorrectionAudio)
        releaseHeldInput()
    }

    private func markRevoked(keepingCorrectionAudio: Bool) {
        let now = ContinuousClock.now
        state.withLock {
            if $0.stopRequestedAt == nil { $0.stopRequestedAt = now }
            if $0.stopAcknowledgedAt == nil { $0.stopAcknowledgedAt = now }
            $0.correctionPaused = keepingCorrectionAudio && (!$0.revoked || $0.correctionPaused)
            $0.remoteStop = false
            $0.interruptedEditSealed = false
            $0.revoked = true
        }
    }

    /// Every way of losing authority ends here, always outside the lock. On the main actor
    /// held input is up before this returns. The driver belongs to the main actor, so other
    /// threads queue the release there instead of leaving it to the driver's next step.
    private func releaseHeldInput() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { releaseHeldInputNow() }
        } else {
            Task { @MainActor in self.releaseHeldInputNow() }
        }
    }

    @MainActor private func releaseHeldInputNow() {
        // An interruption may have been settled while a queued release waited.
        guard state.withLock({ !$0.active }) else { return }
        inputDriver?.releaseAllHeldInputs()
        taskReference?.revoke()
    }

    /// The retiring controls stream can only withdraw the replacement's authority.
    /// Revocation during normal teardown must not erase an ordered Stop or Mic off.
    package func fenceReplacement(_ gate: LiveExecutionAuthority) -> Bool {
        // Immutable after construction. A controls-only gate can never be a
        // destination, so lock ordering is always controls -> writer.
        guard !gate.state.withLock({ $0.controlsOnly }) else { return false }
        return state.withLock {
            guard $0.controlsOnly, !$0.takeoverVeto, $0.replacement == nil, gate !== self else { return false }
            gate.state.withLock { $0.awaitingVoice = true }
            $0.replacement = gate
            return true
        }
    }

    package var takeoverVetoed: Bool { state.withLock { $0.takeoverVeto } }

    package func finishReplacement(confirmed: Bool = true) -> Bool {
        state.withLock {
            if confirmed && !$0.takeoverVeto {
                $0.replacement?.state.withLock { $0.awaitingVoice = false }
            }
            $0.replacement = nil
            return !$0.takeoverVeto
        }
    }

    /// Finish the writer transition before publishing the veto. Only the
    /// caller releases held input, after both locks have been dropped.
    func latchTakeoverVeto() -> LiveExecutionAuthority? {
        state.withLock { source in
            guard source.controlsOnly else { return nil }
            source.replacement?.markRevoked(keepingCorrectionAudio: false)
            source.takeoverVeto = true
            return source.replacement
        }
    }

    /// Called by the socket reader before buffering for the main actor.
    /// A correction fences even commands already queued for the previous turn.
    func received(_ event: BrainServerEvent) {
        // Latch reader loss before the main actor can detach the controls socket.
        // Local teardown calls revoke() directly and must not look like reader loss.
        switch event {
        case .spokenTaskStop, .spokenMicOff, .voiceStopped, .disconnected, .liveState, .voiceUnavailable, .terminalBudget:
            latchTakeoverVeto()?.releaseHeldInput()
        default: break
        }
        switch event {
        case .taskStarted:
            state.withLock { $0.canvasDispatched = false }
        case .execute(let action):
            // The ordered reader sees the command before any executor can run.
            // The first native commit permanently removes this negative receipt.
            state.withLock {
                if action.kind == "canvas",
                   !["pan", "zoom", "resize", "marquee"].contains(action.args.canvas_op ?? "") {
                    $0.canvasDispatched = true
                }
                guard $0.lastCommandID != action.id else { return }
                $0.lastCommandID = action.id
                $0.unwrittenCommand = $0.command == nil && !$0.unresolved ? action.id : nil
            }
        case .spokenTaskStop, .spokenMicOff, .voiceStopped, .liveState("stopped"):
            let now = ContinuousClock.now
            state.withLock {
                if $0.stopRequestedAt == nil { $0.stopRequestedAt = now }
                if $0.stopAcknowledgedAt == nil { $0.stopAcknowledgedAt = now }
                $0.correctionPaused = false
                $0.remoteStop = !$0.revoked
                $0.revoked = true
            }
            releaseHeldInput()
        case .taskPausing:
            pauseForCorrection()
        case .disconnected, .liveState, .voiceUnavailable, .terminalBudget:
            revoke()
        case .taskUpdated("stopped", _):
            let now = ContinuousClock.now
            state.withLock {
                if $0.stopRequestedAt == nil { $0.stopRequestedAt = now }
                if $0.stopAcknowledgedAt == nil { $0.stopAcknowledgedAt = now }
                $0.interruptions += 1
                $0.revision &+= 1
            }
            releaseHeldInput()
        default:
            break
        }
    }

    package func awaitingFirstWrite(of command: String) -> Bool {
        state.withLock { $0.active && $0.unwrittenCommand == command }
    }

    /// A local comparison cannot outlive the original unwritten command.
    /// Check monitor health outside the lock, then sample every veto together.
    package func motionComparisonCurrent(revision: UInt64, command: String) -> Bool {
        checkMonitor()
        return state.withLock {
            $0.active && $0.revision == revision && !$0.takeoverVeto && $0.stopRequestedAt == nil &&
                !$0.unresolved && $0.unwrittenCommand == command
        }
    }

    func takeUnsentCorrectionCommand() -> String? {
        state.withLock { state in
            guard state.correctionPaused, !state.unresolved else { return nil }
            defer { state.unwrittenCommand = nil }
            return state.unwrittenCommand
        }
    }

    /// A stopped edit can return evidence, never resume this writer.
    func sealInterruptedEdit(revision: UInt64) -> Bool {
        state.withLock {
            guard (!$0.revoked || $0.remoteStop), $0.interruptions == 1,
                  $0.revision == revision &+ 1 else { return false }
            $0.remoteStop = false
            $0.interruptedEditSealed = true
            $0.revoked = true
            $0.unresolved = true
            return true
        }
    }

    @MainActor func confirmInterruptedEdit(revision: UInt64) -> Bool {
        let accepted = state.withLock {
            guard $0.interruptedEditSealed, $0.unresolved, $0.interruptions == 1,
                  $0.revision == revision &+ 1 else { return false }
            $0.interruptedEditSealed = false
            return true
        }
        let settle = interruptedEditSettlement
        interruptedEditSettlement = nil
        guard accepted, settle?() != false else { return false }
        state.withLock { $0.unresolved = false }
        return true
    }

    /// Only the ordered UI consumer can retire an interrupted turn, after
    /// clearing the old review and task. Never resume an ambiguous write.
    public func finishInterruption() {
        state.withLock {
            if $0.unresolved { $0.revoked = true }
            if $0.interruptions > 0 { $0.interruptions -= 1 }
        }
    }

    /// Earliest permissible presentation time for post-write visual evidence.
    package var lastWriteTimestamp: Double? { state.withLock { $0.lastWrite } }

    public var hasUnresolvedWrite: Bool { state.withLock { $0.unresolved } }

    private func checkMonitor() {
        let health = state.withLock { $0.monitorHealthy }
        if health?() == false { revoke() }
    }

    public var activeRevision: UInt64? {
        checkMonitor()
        return state.withLock { $0.active ? $0.revision : nil }
    }

    package var needsCanvasProof: Bool { state.withLock { $0.canvasDispatched } }

    package var acceptsTakeoverControl: Bool {
        let healthy = state.withLock { $0.monitorHealthy }
        return healthy?() == true && state.withLock {
            $0.admitted && $0.controlsOnly && !$0.takeoverVeto && $0.correctionPaused && !$0.unresolved && $0.interruptions == 0
        }
    }

    var allowsLiveAudio: Bool { state.withLock { !$0.revoked || $0.correctionPaused } }

    var isRevoked: Bool { state.withLock { $0.revoked } }

    public var isActive: Bool { activeRevision != nil }

    /// Keep the monitor healthy during user-led teaching, but suspend all
    /// writes before allowing physical input. Re-arm before lifting the fence.
    package func setLessonWaiting(_ waiting: Bool, detector: HumanTakeoverDetector?) {
        if waiting { state.withLock { $0.lessonWaiting = true } }
        detector?.setLessonWaiting(waiting)
        if !waiting { state.withLock { $0.lessonWaiting = false } }
    }

    func setReviewWaiting(_ waiting: Bool) {
        state.withLock { $0.reviewWaiting = waiting }
    }

    /// Only the local permit replay-cache mutation belongs inside this closure.
    func consume(_ body: () -> Bool) -> Bool {
        checkMonitor()
        return state.withLockUnchecked {
            $0.inputAllowed && body()
        }
    }

    func beginCommand(revision: UInt64, expiresAt: Double, commandID: String? = nil) -> Bool {
        checkMonitor()
        return state.withLock {
            guard $0.inputAllowed, $0.revision == revision, !$0.unresolved,
                  $0.command == nil, expiresAt > Date().timeIntervalSince1970,
                  !Task.isCancelled else { return false }
            $0.command = Command(id: commandID, revision: revision, expiresAt: expiresAt)
            return true
        }
    }

    /// Settle against this command's write boundary, including multipart adapters.
    func endCommand(_ result: DesktopResult) -> DesktopResult {
        checkMonitor()
        return state.withLock {
            guard let command = $0.command else { return .failure("Command state unavailable") }
            $0.command = nil
            if !command.committed {
                if result.dispatchCertainty == .notSent { return result }
                return .refused(result.verified ? "No native effect was dispatched" : result.message)
            }
            // An accepted input is settled, not proven. The caller must observe
            // again before another command can bind to a target.
            let accepted = result.ok && !result.verified && result.dispatchCertainty == .dispatched
            if (result.verified && result.dispatchCertainty == .observedEffect) || result.settledPartial || accepted,
               $0.active, $0.revision == command.revision, !Task.isCancelled {
                $0.unresolved = false
                return result
            }
            if result.dispatchCertainty == .possiblySent && !result.verified && !result.settledPartial { return result }
            return .failure("Native effect uncertain. Inspect the target before continuing.")
        }
    }

    @MainActor func onInterruptedEditConfirmation(_ settle: @escaping () -> Bool) {
        interruptedEditSettlement = settle
    }

    /// A local correction has no remote command or reusable permit. Check
    /// Stop under the same lock as the single commit, even before revocation.
    func commitDraftCorrection(_ id: UUID, revision: UInt64, deadline: ContinuousClock.Instant,
                               expiresAt: Double) -> Bool {
        commitOnce(id, revision: revision, deadline: deadline, expiresAt: expiresAt, replacing: nil)
    }

    func commitOnce(_ id: UUID, revision: UInt64, deadline: ContinuousClock.Instant,
                    expiresAt: Double, replacing original: String?) -> Bool {
        checkMonitor()
        return state.withLock {
            let now = Date().timeIntervalSince1970
            let instant = ContinuousClock.now
            guard mode == .drive, $0.inputAllowed, !$0.takeoverVeto, $0.stopRequestedAt == nil,
                  $0.revision == revision, $0.command == nil, !$0.unresolved, !Task.isCancelled,
                  original == nil || $0.unwrittenCommand == original,
                  instant < deadline, now < expiresAt else { return false }
            $0.command = Command(id: id.uuidString, revision: revision, expiresAt: expiresAt, committed: true)
            $0.unresolved = true
            $0.unwrittenCommand = nil
            $0.lastWrite = now
            $0.lastWriteMonotonic = instant
            return true
        }
    }

    func finishOnce(_ id: UUID, exact: Bool, deadline: ContinuousClock.Instant) -> Bool {
        checkMonitor()
        return state.withLock {
            guard let command = $0.command, command.id == id.uuidString else { return false }
            $0.command = nil
            guard exact, command.committed, $0.unresolved, $0.revision == command.revision,
                  $0.inputAllowed, !$0.takeoverVeto, $0.stopRequestedAt == nil, !Task.isCancelled,
                  ContinuousClock.now < deadline, Date().timeIntervalSince1970 < command.expiresAt else { return false }
            $0.unresolved = false
            return true
        }
    }

    /// Linearization point immediately before each individual native call.
    /// From here on the effect is possible even if the OS call never returns.
    func commitWrite() -> Bool {
        guard !Task.isCancelled, mode == .drive || mode == .background else { return false }
        checkMonitor()
        return state.withLock {
            let now = Date().timeIntervalSince1970
            guard $0.inputAllowed, !Task.isCancelled else { return false }
            if let command = $0.command {
                guard command.revision == $0.revision, command.expiresAt > now else { return false }
                $0.command?.committed = true
            }
            $0.unresolved = true
            $0.unwrittenCommand = nil
            $0.lastWrite = now
            let mono = ContinuousClock.now
            $0.lastWriteMonotonic = mono
            if let ack = $0.stopAcknowledgedAt, mono > ack {
                $0.postStopWrites += 1
            }
            return true
        }
    }

    /// Recheck a committed command without settling the outstanding write.
    func allowsCommittedWrite(revision: UInt64, commandID: String) -> Bool {
        state.withLock {
            guard $0.inputAllowed, $0.revision == revision, !Task.isCancelled, $0.unresolved,
                  let command = $0.command, command.revision == revision, command.committed,
                  let id = command.id, !id.isEmpty, id.utf8.elementsEqual(commandID.utf8) else { return false }
            return command.expiresAt > Date().timeIntervalSince1970
        }
    }

    /// A confirmed focus change permits the next part of this command.
    /// Keep the commit history and never restore its no-write receipt.
    func settleForeground(revision: UInt64) -> Bool {
        checkMonitor()
        return state.withLock {
            guard $0.inputAllowed, $0.revision == revision, !Task.isCancelled,
                  let command = $0.command, command.revision == revision, command.committed,
                  command.expiresAt > Date().timeIntervalSince1970, $0.unresolved else { return false }
            $0.unresolved = false
            return true
        }
    }

    func verified() {
        state.withLock {
            if !$0.revoked && $0.interruptions == 0 { $0.unresolved = false }
        }
    }
}
