import CanopyBrainClient
import Combine
import Foundation

extension LiveSessionController {
    struct PendingMotion {
        let refusal: MotionRefusal
        let grantID: UUID
        let authorityCurrent: @MainActor () -> Bool
        let foregroundCurrent: @MainActor () -> Bool
        let compare: @MainActor (MotionReference) -> Bool
        let current: @MainActor () -> Bool
        var draftWatch: AnyCancellable?

        // Privacy checks sample focus before walking the tree. Recheck the exact
        // window afterwards, with a local veto on either side of that AX read.
        @MainActor func postConsentCurrent() -> Bool {
            authorityCurrent() && foregroundCurrent() && authorityCurrent()
        }
    }

    /// Obtain the pin before ordinary post-action observation replaces the binding.
    /// This path needs no new capture and delivers only the existing unsent result.
    func stageMotionRefusal(_ action: DesktopAction, result: DesktopResult, session: String) -> Bool {
        guard let executor, let grant,
              let refusal = MotionRefusal(executor: executor, action: action, result: result,
                                          session: session, grant: grant) else { return false }
        return stageMotionRefusal(refusal, command: action.id)
    }

    func stageMotionRefusal(_ refusal: MotionRefusal, command: String) -> Bool {
        guard let executor, let conn = connection, let stream = windowStream, let target = boundTarget,
              target.window != nil, stream.target == target, let gate = authority, let revision = gate.activeRevision,
              let turn = currentTurn, !turn.uncertain, !turn.hasVerifiedAction, !turn.usedAppNotes,
              let grant else { return false }
        let entry = turn.entryID
        let scope = sharingScope
        let observation = observationGeneration
        let consent = stream.consentRevision
        let capture = stream.currentGeneration
        let layout = stream.currentLayoutRevision
        let window = stream.currentScope
        // The command's write consent ends with executeServerAction. This check belongs
        // to the local comparison and must remain valid through the entire AX read.
        let authorityCurrent: @MainActor () -> Bool = { [weak self, weak gate] in
            guard let self, let gate else { return false }
            return self.authority === gate && self.takeoverDetector?.isArmed == true &&
                self.correctionPhase == .idle && !Task.isCancelled &&
                gate.motionComparisonCurrent(revision: revision, command: command)
        }
        let current: @MainActor () -> Bool = {
            [weak self, weak conn, weak stream, weak executor] in
            guard let self, let conn, let stream, let executor else { return false }
            return self.connection === conn && self.connectionState == .connected &&
                self.activeEntryID == entry && self.observationGeneration == observation &&
                self.activeMode == .drive && !self.external && !self.micEnabled && !self.isLiveStreaming &&
                self.executor === executor &&
                !executor.captureHeld && !executor.scopeRevoked && !executor.hasSensitiveContent &&
                self.windowStream === stream && stream.isStreaming && !stream.hasPendingLocalNotice &&
                stream.consentRevision == consent && stream.currentGeneration == capture &&
                stream.currentLayoutRevision == layout && stream.currentScope == window &&
                self.boundTarget == target && self.targetIsCurrent &&
                self.screenCaptureEnabled && self.picturesAllowed && self.actionScopeIsCurrent(scope) &&
                !self.preferences.unreadable && self.preferences.effective.driveConsent &&
                self.preferences.effective.confirmations && self.groundedGuideStillValid &&
                authorityCurrent()
        }
        guard current() else { return false }
        let pending = PendingMotion(refusal: refusal, grantID: grant.id, authorityCurrent: authorityCurrent,
                                    foregroundCurrent: { [weak self] in self?.foreground() == target },
                                    compare: { [weak executor] reference in
            executor?.compareMotion(reference, in: target, readAllowed: current) == true
        }, current: current)
        retainMotion(pending, until: refusal.frameDeadline)
        return true
    }

    func retainMotion(_ pending: PendingMotion, until deadline: ContinuousClock.Instant) {
        var pending = pending
        let refusal = pending.refusal
        // Published emits before the setter. Only edits continuing a typed draft may follow
        // the initial empty draft. Clearing it or superseding it consumes the comparison.
        pending.draftWatch = draft.$text.dropFirst().sink { [weak self, weak refusal] next in
            guard let self, let refusal, self.pendingMotion?.refusal === refusal else { return }
            if !self.draft.assigningEditorText || refusal.editorDeadline == nil || next.isEmpty ||
                (!self.draft.text.isEmpty && !self.draft.isTypedSubmission(self.draft.text)) {
                self.pendingMotion = nil
            }
        }
        pendingMotion = pending
        Task { @MainActor [weak self, weak refusal] in
            try? await Task.sleep(until: deadline)
            guard let refusal, self?.pendingMotion?.refusal === refusal else { return }
            // Settlement replaces the short receipt timeout with one fixed editor deadline.
            if let editor = refusal.editorDeadline, editor > deadline { return }
            self?.pendingMotion = nil
        }
    }

    func acknowledgeMotionRefusal(_ event: BrainServerEvent) {
        guard let pending = pendingMotion else { return }
        pendingMotion = nil
        guard taskStarted, isRunning, !nativeActionPending, draft.text.isEmpty, currentTurn?.entryID == activeEntryID,
              currentTurn?.uncertain == false, grant?.id == pending.grantID, pending.current(),
              pending.refusal.acknowledge(event, draft: draft.revision),
              let deadline = pending.refusal.editorDeadline else { return }
        retainMotion(pending, until: deadline)
    }

    func composerFocusChanged(_ current: (@MainActor () -> Bool)?) {
        if let current, current() {
            composerFocus = current
            openComposerIfFocused()
        } else {
            composerFocus = nil
            retireComposer()
        }
    }

    func openComposerIfFocused() {
        guard composerFocused, !isRunning, !taskStarted, grant == nil, currentTurn == nil,
              !nativeActionPending, pendingApproval == nil, !micEnabled, !isLiveStreaming,
              activeMode == .drive, !external, draft.text.isEmpty else { return }
        if let pending = pendingDraftCorrection, pending.entry == activeEntryID,
           pending.revision == draft.revision, !liveEnabled, pending.current() {
            takeoverDetector?.beginComposer(.draft(pending.entry), until: pending.deadline)
        } else if let pending = pendingMotion, pending.current(), let deadline = pending.refusal.editorDeadline {
            takeoverDetector?.beginComposer(.motion(pending.grantID), until: deadline)
        }
    }

    /// Reserve the explicit local request even on expiry or duplicate submission.
    /// Never forward it to an unconstrained planner or restore an earlier action.
    func handleMotionRequest(_ text: String, typed: Bool) -> Bool {
        let pending = pendingMotion
        let edited = pending.map { takeoverDetector?.endComposer(.motion($0.grantID)) == true } == true
        pendingMotion = nil
        guard MotionRefusal.matches(text) else { return false }
        return MotionComparison.bounded(until: pending?.refusal.editorDeadline ?? .now) {
            comparePendingMotion(pending, edited: edited, text: text, typed: typed)
        }
    }

    private func comparePendingMotion(_ pending: PendingMotion?, edited: Bool, text: String, typed: Bool) -> Bool {
        guard edited, composerFocused, !taskStarted, !isRunning, currentTurn == nil, grant == nil, !nativeActionPending,
              pendingApproval == nil, let pending, pending.current(),
              typed, draft.isTypedSubmission(text), pending.refusal.editorDeadline != nil else {
            draft.notice = "No current target for this request. Nothing moved."
            statusLine = draft.notice
            return true
        }
        let revision = draft.revision
        let matched = pending.refusal.request(text, typed: typed, draft: revision,
                                              authorityCurrent: { pending.postConsentCurrent() }) { reference in
            pending.current() && pending.compare(reference) && pending.current() &&
                draft.revision == revision && draft.isTypedSubmission(text)
        }
        draft.notice = matched
            ? "The same accessible element was found. Nothing moved or was approved."
            : "Couldn’t confirm the same target. Nothing moved."
        statusLine = draft.notice
        return true
    }
}
