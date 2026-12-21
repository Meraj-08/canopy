import Foundation
import os

/// One connection's native authority. Never hold this lock over AX, AppKit,
/// network I/O or cleanup. A revoked instance cannot be admitted again.
public final class LiveExecutionAuthority: Sendable {
    private struct State {
        var admitted = false
        var revoked = false
        var interruptions = 0
        var remoteStop = false
        var revision: UInt64 = 0
        var active: Bool { admitted && !revoked && interruptions == 0 }
        var monitorHealthy: (@Sendable () -> Bool)?
        var lessonWaiting = false
        var unresolved = false
        var lastWrite: Double?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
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
            $0.revoked = true
            $0.unresolved = true
            return true
        }
    }

    func confirmInterruptedEdit(revision: UInt64) -> Bool {
        state.withLock {
            guard $0.revoked, $0.unresolved, $0.interruptions == 1,
                  $0.revision == revision &+ 1 else { return false }
            $0.unresolved = false
            return true
        }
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

    /// Only the local permit replay-cache mutation belongs inside this closure.
    func consume(_ body: () -> Bool) -> Bool {
        checkMonitor()
        return state.withLockUnchecked {
            $0.active && !$0.lessonWaiting && body()
        }
    }

    /// Linearization point immediately before each individual native call.
    /// From here on the effect is possible even if the OS call never returns.
    func commitWrite() -> Bool {
        guard !Task.isCancelled, mode == .drive || mode == .background else { return false }
        checkMonitor()
        return state.withLock {
            guard $0.active, !$0.lessonWaiting else { return false }
            $0.unresolved = true
            $0.lastWrite = Date().timeIntervalSince1970
            return true
        }
    }

    func verified() {
        state.withLock {
            if !$0.revoked && $0.interruptions == 0 { $0.unresolved = false }
        }
    }
}
