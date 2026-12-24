import Foundation
import os

/// One connection's native authority. Never hold this lock over AX, AppKit,
/// network I/O or cleanup. A revoked instance cannot be admitted again.
public final class LiveExecutionAuthority: Sendable {
    private struct Command {
        let revision: UInt64
        let expiresAt: Double
        var committed = false
    }

    private struct State {
        var admitted = false
        var revoked = false
        var interruptions = 0
        var remoteStop = false
        var interruptedEditSealed = false
        var revision: UInt64 = 0
        var active: Bool { admitted && !revoked && interruptions == 0 }
        var monitorHealthy: (@Sendable () -> Bool)?
        var lessonWaiting = false
        var reviewWaiting = false
        var inputAllowed: Bool { active && !lessonWaiting && !reviewWaiting }
        var unresolved = false
        var lastWrite: Double?
        var command: Command?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    @MainActor private var interruptedEditSettlement: (() -> Bool)?
    public let mode: BrainExecutionMode

    public init(mode: BrainExecutionMode) {
        self.mode = mode
    }

    public func admit(detector: HumanTakeoverDetector?) -> Bool {
        admit {
            guard let detector, detector.isArmed, detector.startLiveMonitor() else { return nil }
            return { detector.isArmed && detector.isMonitoring }
        }
    }

    func admit(startMonitor: () -> (@Sendable () -> Bool)?) -> Bool {
        let health = mode == .drive ? startMonitor() : nil
        guard mode != .drive || health?() == true else { return false }
        return state.withLock {
            guard !$0.admitted, !$0.revoked else { return false }
            $0.monitorHealthy = health
            $0.admitted = true
            return true
        }
    }

    public func revoke() {
        state.withLock {
            $0.remoteStop = false
            $0.interruptedEditSealed = false
            $0.revoked = true
        }
    }

    /// Called by the socket reader before buffering for the main actor.
    /// A correction fences even commands already queued for the previous turn.
    func received(_ event: BrainServerEvent) {
        switch event {
        case .voiceStopped, .liveState("stopped"):
            state.withLock {
                $0.remoteStop = !$0.revoked
                $0.revoked = true
            }
        case .disconnected, .liveState, .voiceUnavailable:
            revoke()
        case .taskUpdated("stopped", _):
            state.withLock {
                $0.interruptions += 1
                $0.revision &+= 1
            }
        default:
            break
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

    func beginCommand(revision: UInt64, expiresAt: Double) -> Bool {
        checkMonitor()
        return state.withLock {
            guard $0.inputAllowed, $0.revision == revision, !$0.unresolved,
                  $0.command == nil, expiresAt > Date().timeIntervalSince1970,
                  !Task.isCancelled else { return false }
            $0.command = Command(revision: revision, expiresAt: expiresAt)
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
            if (result.verified && result.dispatchCertainty == .observedEffect) || result.partialChange || accepted,
               $0.active, $0.revision == command.revision, !Task.isCancelled {
                $0.unresolved = false
                return result
            }
            if result.dispatchCertainty == .possiblySent && !result.verified && !result.partialChange { return result }
            return .failure("Native effect uncertain. Inspect the target before continuing.")
        }
    }

    @MainActor func onInterruptedEditConfirmation(_ settle: @escaping () -> Bool) {
        interruptedEditSettlement = settle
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
            $0.lastWrite = now
            return true
        }
    }

    func verified() {
        state.withLock {
            if !$0.revoked && $0.interruptions == 0 { $0.unresolved = false }
        }
    }
}
