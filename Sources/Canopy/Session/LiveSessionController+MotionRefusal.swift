import CanopyBrainClient
import Foundation

extension LiveSessionController {
    struct PendingMotion {
        let refusal: MotionRefusal
        let grantID: UUID
        let current: @MainActor () -> Bool
    }

    /// Obtain the pin before ordinary post-action observation replaces the binding.
    /// This path needs no new capture and delivers only the existing unsent result.
    func stageMotionRefusal(_ action: DesktopAction, result: DesktopResult, session: String) -> Bool {
        guard let executor, let conn = connection, let stream = windowStream, let target = boundTarget,
              target.window != nil, stream.target == target, let gate = authority, let revision = gate.activeRevision,
              let turn = currentTurn, !turn.uncertain, !turn.hasVerifiedAction, !turn.usedAppNotes,
              let grant, let refusal = MotionRefusal(executor: executor, action: action, result: result,
                                                     session: session, grant: grant) else { return false }
        let command = action.id
        let entry = turn.entryID
        let scope = sharingScope
        let observation = observationGeneration
        let pending = PendingMotion(refusal: refusal, grantID: grant.id) {
            [weak self, weak conn, weak stream, weak executor, weak gate] in
            guard let self, let conn, let stream, let gate, let executor else { return false }
            return self.connection === conn && self.connectionState == .connected &&
                self.activeEntryID == entry && self.observationGeneration == observation &&
                self.activeMode == .drive && !self.external && !self.micEnabled && !self.isLiveStreaming &&
                self.executor === executor &&
                !executor.captureHeld && !executor.scopeRevoked && !executor.hasSensitiveContent &&
                self.windowStream === stream && self.boundTarget == target && self.targetIsCurrent &&
                self.screenCaptureEnabled && self.picturesAllowed && self.actionScopeIsCurrent(scope) &&
                self.preferences.effective.driveConsent && self.authority === gate && !gate.takeoverVetoed &&
                gate.awaitingFirstWrite(of: command) && !gate.hasUnresolvedWrite &&
                gate.stopTimingSnapshot().stopRequestedAt == nil &&
                gate.activeRevision == revision && self.correctionPhase == .idle && !Task.isCancelled
        }
        guard pending.current() else { return false }
        pendingMotion = pending
        Task { @MainActor [weak self, weak refusal] in
            try? await Task.sleep(for: .seconds(BoundedMotionPolicy.maxAllowedFrameAgeSeconds))
            if let refusal, self?.pendingMotion?.refusal === refusal { self?.pendingMotion = nil }
        }
        return true
    }

    func acknowledgeMotionRefusal(_ event: BrainServerEvent) {
        guard let pending = pendingMotion else { return }
        pendingMotion = nil
        guard taskStarted, isRunning, !nativeActionPending, draft.text.isEmpty, currentTurn?.entryID == activeEntryID,
              currentTurn?.uncertain == false, grant?.id == pending.grantID, pending.current(),
              pending.refusal.acknowledge(event, draft: draft.revision) else { return }
        pendingMotion = pending
    }

    func motionComposerFocusChanged(_ focused: Bool) {
        guard focused != motionComposerFocused else { return }
        motionComposerFocused = focused
        if focused { openMotionComposerIfFocused() }
        else { pendingMotion = nil }
    }

    func openMotionComposerIfFocused() {
        guard motionComposerFocused, !isRunning, !taskStarted, grant == nil, currentTurn == nil,
              !nativeActionPending, pendingApproval == nil, let pending = pendingMotion,
              pending.current(), let deadline = pending.refusal.editorDeadline else { return }
        takeoverDetector?.beginMotionComposer(until: deadline)
    }

    /// Reserve the explicit local request even on expiry or duplicate submission.
    /// Never forward it to an unconstrained planner or restore an earlier action.
    func handleMotionRequest(_ text: String, typed: Bool) -> Bool {
        let pending = pendingMotion
        let edited = takeoverDetector?.endMotionComposer() == true
        pendingMotion = nil
        guard MotionRefusal.matches(text) else { return false }
        guard edited, motionComposerFocused, !taskStarted, !isRunning, currentTurn == nil, grant == nil, !nativeActionPending,
              pendingApproval == nil, let pending, pending.current(),
              pending.refusal.request(text, typed: typed && draft.isTypedSubmission(text),
                                      draft: draft.revision) != nil else {
            draft.notice = "No current target for this request. Nothing moved."
            statusLine = draft.notice
            return true
        }
        draft.notice = "New move requested. Pip can’t verify that same target for a new approval yet. Nothing moved."
        statusLine = draft.notice
        return true
    }
}
