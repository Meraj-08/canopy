import CanopyBrainClient
import CanopyOverlay
import CanopySpeech
import Foundation

extension LiveSessionController {
    func liveAudioIsCurrent(at now: ContinuousClock.Instant = .now) -> Bool {
        micEnabled && confirmedVoice != nil && lastAudio.duration(to: now) < .seconds(3)
    }

    /// Check before finishTurn clears reviews, pending steps and uncertainty.
    /// Completion can keep a recording alive, never start or renew one.
    func canKeepListening(after status: String, pendingSteps: Bool) -> Bool {
        guard ["completed", "verified", "response", "preview"].contains(status),
              taskStarted, currentTurn?.uncertain == false, !pendingSteps,
              pendingApproval == nil, !nativeActionPending, unresolvedActions.isEmpty,
              !taskView.steps.contains(where: { $0.mark == .unsure || $0.mark == .sent }),
              connectedMode == activeMode, let gate = connection?.authority,
              canInstallConnection(gate), !gate.hasUnresolvedWrite,
              correctionPhase == .idle, interruptedEdit == nil, hudVisible != false else { return false }
        // A user can opt in while an existing task is still running.
        return isLiveStreaming ? liveAudioIsCurrent() : requestedVoice != nil
    }

    /// The recording and restrictive read gate span tasks. Each query still
    /// needs its own conversation entry, writer grant and fresh observation.
    func beginLiveVoiceTurn(requestID: String, on conn: BrainConnection) -> Bool {
        guard voiceHandoff == nil, connection === conn, connectedMode == activeMode, let gate = conn.authority,
              canInstallConnection(gate), !gate.hasUnresolvedWrite, liveAudioIsCurrent(),
              !isRunning, !taskStarted, currentTurn == nil, pendingApproval == nil,
              !external, !reviewedVoice.isActive, correctionPhase == .idle, pausedTask == nil,
              interruptedEdit == nil, unreportedReservationGeneration != generation, !preferences.unreadable,
              let target = boundTarget, foreground() == target, canStart(activeMode, target: target),
              !stopIfSharingWithdrawn(), liveVoiceQueries.insert(requestID).inserted,
              reserve(requestID, mode: activeMode) else { return false }

        if activeMode == .drive, let detector = takeoverDetector, detector.scope == .nothing,
           !detector.claimInput(quietMs: 0) {
            release(stopped: true)
            return false
        }
        discardVoiceDraft()
        guard beginTurn(goal: "", target: target, mode: activeMode, liveVoice: true) else {
            release(stopped: true)
            return false
        }
        if executor?.generalActions == true, generalAccess().reuse(general: true) == .stop {
            finishTurn(.blocked, summary: "Voice access changed.")
            release(stopped: true)
            return false
        }
        liveVoiceEntryID = currentTurn?.entryID
        replyTurn = ReplyTurn(id: requestID)
        isRunning = true
        progressConversation = conversations.selectedID
        progressPrivate = conversations.isPrivate
        beginHandoffProgress(goal: "", mode: activeMode)
        statusLine = "Checking voice target…"
        companion.transition(to: .thinking, text: statusLine)
        return true
    }
}
