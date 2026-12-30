import CanopyBrainClient
import Combine
import Foundation

extension LiveSessionController {
    @MainActor struct PendingMotion {
        let refusal: MotionRefusal
        let grantID: UUID
        var visibility = MotionVisibility { nil }
        #if DEBUG
        var pointer = MotionPointer()
        #else
        var pointer: MotionPointer { MotionPointer() }
        #endif
        let validate: @MainActor () async -> Bool
        let authorityCurrent: @MainActor () -> Bool
        let foregroundCurrent: @MainActor () -> Bool
        let compare: @MainActor (MotionReference) -> Bool
        let current: @MainActor () -> Bool
        var draftWatch: AnyCancellable?

        // Privacy checks sample focus before walking the tree. Recheck the exact
        // window afterwards, with a local veto on either side of that AX read.
        func postConsentCurrent() -> Bool {
            authorityCurrent() && foregroundCurrent() && authorityCurrent()
        }
    }

    /// Obtain the pin before ordinary post-action observation replaces the binding.
    /// This path needs no new capture and delivers only the existing unsent result.
    func stageMotionRefusal(_ action: DesktopAction, result: DesktopResult, session: String) -> Bool {
        guard let executor, let grant,
              let refusal = MotionRefusal(executor: executor, action: action, result: result,
                                          session: session, grant: grant) else { return false }
        return stageMotionRefusal(refusal, command: action.id) { connection in
            await refusal.checkConnection(connection)
        }
    }

    func stageMotionRefusal(_ refusal: MotionRefusal, command: String,
                            validate: @escaping @MainActor (BrainConnection) async -> Bool) -> Bool {
        guard let executor, let conn = connection, let stream = windowStream, let target = boundTarget,
              target.window != nil, stream.target == target, let gate = authority, let revision = gate.activeRevision,
              let turn = currentTurn, !turn.uncertain, !turn.hasVerifiedAction, !turn.usedAppNotes,
              let grant, let broker = localWriter, broker.pinMotionRefusal(grant, command: command) else { return false }
        let original = grant.id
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
            return self.authority === gate && self.localWriter === broker && self.takeoverDetector?.isArmed == true &&
                self.correctionPhase == .idle && !Task.isCancelled &&
                refusal.writerCurrent(gate, revision: revision) &&
                (self.grant == nil ? broker.motionWriterCurrent(original) : broker.motionRefusalCurrent(original, finished: false))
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
        // Native cleanup clears the executor callback. Keep its live lookup across panel changes.
        let visibility = MotionVisibility(passiveOverlayID: executor.passiveOverlayID ?? { [weak self] in
            self?.overlayController.passiveWindowID
        })
        let pending = PendingMotion(refusal: refusal, grantID: grant.id, visibility: visibility, validate: { [weak conn] in
            guard let conn else { return false }
            return await validate(conn)
        }, authorityCurrent: authorityCurrent,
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
            if let review = refusal.reviewDeadline {
                guard .now >= review, refusal.delivering == nil else { return }
                self?.draft.notice = "Target recheck expired. Nothing moved."
                self?.statusLine = "Target recheck expired. Nothing moved."
            } else if let editor = refusal.editorDeadline, editor > deadline { return }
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
        let witness = MotionComparison.bounded(until: pending?.refusal.editorDeadline ?? .now) {
            comparePendingMotion(pending, edited: edited, text: text, typed: typed)
        }
        if let witness, let pending, let deadline = pending.refusal.reviewDeadline, boundTarget != nil, windowStream != nil, executor != nil, !worksBehind {
            // The consumed refusal can no longer admit typing. Its draft watcher now
            // retires this review on *any* edit, including restoring the same text.
            let revision = draft.revision
            pendingMotion = pending
            Task { @MainActor [weak self] in
                await self?.reviewMotion(witness, pending: pending, deadline: deadline, draftID: revision)
            }
        }
        return true
    }

    private func comparePendingMotion(_ pending: PendingMotion?, edited: Bool, text: String, typed: Bool) -> MotionReference? {
        guard edited, composerFocused, !taskStarted, !isRunning, currentTurn == nil, grant == nil, !nativeActionPending,
              pendingApproval == nil, let pending, pending.current(),
              typed, draft.isTypedSubmission(text), pending.refusal.editorDeadline != nil else {
            draft.notice = "No current target for this request. Nothing moved."
            statusLine = draft.notice
            return nil
        }
        let revision = draft.revision
        var witness: MotionReference?
        let matched = pending.refusal.request(text, typed: typed, draft: revision,
                                              authorityCurrent: { pending.postConsentCurrent() }) { reference in
            guard pending.current(), pending.compare(reference), pending.current(),
                  draft.revision == revision, draft.isTypedSubmission(text) else { return false }
            witness = reference
            return true
        }
        draft.notice = matched
            ? "The same accessible element was found. Nothing moved or was approved."
            : "Couldn’t confirm the same target. Nothing moved."
        statusLine = draft.notice
        return matched ? witness : nil
    }

    private func reviewMotion(_ reference: MotionReference, pending: PendingMotion,
                              deadline: ContinuousClock.Instant, draftID: UUID) async {
        defer { pending.refusal.finishReview() }
        let ownsReview: @MainActor @Sendable () -> Bool = { [self] in
            pendingMotion?.refusal === pending.refusal && pending.refusal.reviewDeadline == deadline &&
                draft.revision == draftID
        }
        guard ownsReview(), let stream = windowStream, let executor, let target = boundTarget,
              let detector = takeoverDetector else { return }
        let current: @MainActor @Sendable () -> Bool = { [self] in
            ownsReview() && composerFocused && !worksBehind && !taskStarted && !isRunning &&
                grant == nil && currentTurn == nil && pendingApproval == nil && !nativeActionPending &&
                draft.isTypedSubmission(draft.text) && pending.refusal.reviewCurrent(authorityCurrent: { pending.postConsentCurrent() }) {
                    executor.motionWindowCurrent(in: target, readAllowed: pending.current)
                } && ownsReview()
        }
        var result = "Target recheck unavailable. Nothing moved."
        defer {
            if ownsReview() {
                pendingMotion = nil
                draft.notice = result
                statusLine = result
            }
        }
        guard current(), !detector.reviewPending, await pending.validate(),
              current(), !detector.reviewPending else { return }
        let question = MotionRefusal.confirmation(for: target)
        var declined = false
        let approved = await reviewPanel.confirmAction(question, deadline: deadline, onDecline: { declined = true }, pointer: { number in
            ApprovalPointer(detector: detector, window: number, overlay: pending.visibility.passiveOverlayID()) { [weak self] in
                self?.statusLine = "Keep the mouse still for the local target check."
            }
        }, current: current)
        guard approved, current(), !detector.reviewPending else {
            // Pointer settlement and the editor timer may resume in either order.
            if .now >= deadline { result = "Target recheck expired. Nothing moved." }
            else if declined { result = "Recheck declined. Nothing moved." }
            return
        }
        let verified = await stream.checkMotionStill(until: deadline, current: current) { bounds in
            executor.compareMotion(reference, in: target, capturedBounds: bounds, readAllowed: current)
        }
        if verified && current() {
            result = "Verified the same accessible target in the shared window. Nothing moved."
            guard let connection, let broker = localWriter, let gate = authority else { return }
            let outcome = await pending.refusal.reviewMove(connection: connection, broker: broker,
                original: pending.grantID, gate: gate, visibility: pending.visibility, current: current, decide: { question, placement in
                    guard !detector.reviewPending else { return false }
                    let allowed = await reviewPanel.confirmAction(question, deadline: deadline, motion: placement, pointer: { number in
                        ApprovalPointer(detector: detector, window: number, overlay: pending.visibility.passiveOverlayID()) { [weak self] in
                            self?.statusLine = "Keep the mouse still for the move."
                        }
                    }, current: current)
                    return allowed && !detector.reviewPending
                }, capture: {
                    await stream.checkMotionStill(until: deadline, current: current) { bounds in
                        executor.compareMotion(reference, in: target, capturedBounds: bounds, readAllowed: current)
                    }
                }, compare: {
                    executor.compareMotion(reference, in: target, capturedBounds: stream.currentScope?.bounds,
                                           readAllowed: current)
                }, pointer: pending.pointer)
            switch outcome {
            case .verified: result = "Verified the pointer moved to the rechecked target. No click."
            case .uncertain: result = "The pointer may have moved. Check its position before continuing."
            case .notSent: result = "Move canceled or unavailable. Nothing moved."
            case nil: break
            }
        }
    }
}
