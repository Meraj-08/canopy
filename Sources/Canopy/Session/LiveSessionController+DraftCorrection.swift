import CanopyBrainClient
import Foundation

@MainActor
final class PendingDraftCorrection {
    var comparison: DraftComparison?
    let entry: UUID
    let revision: UUID
    let deadline: ContinuousClock.Instant
    let current: @MainActor () -> Bool
    let compare: @MainActor (Substring) -> Bool

    init(entry: UUID, revision: UUID, deadline: ContinuousClock.Instant,
         current: @escaping @MainActor () -> Bool, compare: @escaping @MainActor (Substring) -> Bool) {
        self.entry = entry
        self.revision = revision
        self.deadline = deadline
        self.current = current
        self.compare = compare
    }
}

extension LiveSessionController {
    func stageDraftComparison(_ comparison: DraftComparison, turn: ConversationTurn) {
        guard turn.canCompareDraft, turn.confirmedDraftDecline, !turn.usedAppNotes, !liveEnabled, !isLiveStreaming,
              !conversations.isPrivate, draft.text.isEmpty, let conn = connection, let gate = authority,
              let executor, let detector = takeoverDetector, let target = boundTarget, target.window != nil else { return }
        let scope = sharingScope
        let observed = observationGeneration
        let current: @MainActor () -> Bool = {
            [weak self, weak conn, weak gate, weak executor, weak detector] in
            guard let self, let conn, let gate, let executor, let detector else { return false }
            return self.accessibilityAllowed() && self.inputMonitoringAllowed() &&
                    self.connection === conn && self.connectionState == .connected && self.authority === gate &&
                    self.executor === executor && self.takeoverDetector === detector && !gate.takeoverVetoed &&
                    self.observationGeneration == observed && self.boundTarget == target && self.targetIsCurrent &&
                    self.actionScopeIsCurrent(scope) && self.generalAccess().sessionAllowed
        }
        stageDraftComparison(comparison, turn: turn, current: current)
    }

    func stageDraftComparison(_ comparison: DraftComparison, turn: ConversationTurn,
                              current: @escaping @MainActor () -> Bool) {
        let pending = PendingDraftCorrection(entry: turn.entryID, revision: draft.revision,
                                             deadline: comparison.expires, current: current, compare: comparison.consume)
        pending.comparison = comparison
        turn.draftComparison = pending
        Task { @MainActor [weak self, weak pending, weak turn, deadline = comparison.expires] in
            try? await Task.sleep(until: deadline, clock: .continuous)
            guard let pending else { return }
            if turn?.draftComparison === pending { turn?.draftComparison = nil }
            if self?.pendingDraftCorrection === pending { self?.pendingDraftCorrection = nil }
        }
    }

    // Reserve malformed and stale attempts too. They must never become planner requests.
    static func draftCorrectionRequested(_ text: String) -> Bool {
        text.lowercased().wholeMatch(of: /\s*correct\s+declined\s+draft\b[\s\S]*/) != nil
    }

    static func draftReplacement(_ text: String) -> Substring? {
        let prefix = "Correct declined draft to "
        guard text.hasPrefix(prefix) else { return nil }
        let literal = text.dropFirst(prefix.count)
        guard !literal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return literal
    }

    // Both editor preflight and controller admission can refuse before routing.
    // Spend the attempt without inspecting the target or changing the refusal.
    func retireRejectedDraftCorrection(_ text: String) {
        guard Self.draftCorrectionRequested(text) else { return }
        cancelDraftCheck()
        pendingDraftCorrection = nil
        currentTurn?.invalidateDraftComparison()
        pendingMotion = nil
    }

    /// Never route a correction to the planner, even if the local or remote check fails.
    func handleDraftCorrection(_ text: String, typed: Bool) -> Bool {
        cancelDraftCheck()
        let pending = pendingDraftCorrection
        let edited = pending.map { takeoverDetector?.endComposer(.draft($0.entry)) == true } == true
        pendingDraftCorrection = nil
        currentTurn?.draftComparison = nil
        guard Self.draftCorrectionRequested(text) else { return false }
        let conflicting = pendingMotion != nil
        pendingMotion = nil
        let revision = draft.revision
        let matched = edited && composerFocused && !conflicting && typed && draft.isTypedSubmission(text) && draft.text.utf8.elementsEqual(text.utf8) &&
            !reviewedVoice.isActive && draft.followUpReview == nil && draft.spokenRequest == nil &&
            !liveEnabled && !isLiveStreaming && !external && !conversations.isPrivate && activeMode == .drive &&
            !isRunning && !taskStarted && currentTurn == nil && grant == nil && !nativeActionPending &&
            pendingApproval == nil && correctionPhase == .idle && pausedTask == nil && historyCheck == nil &&
            pending.map {
                guard let replacement = Self.draftReplacement(text) else { return false }
                return $0.revision != draft.revision && $0.entry == activeEntryID &&
                    conversations.selectedConversation?.entries.last?.id == $0.entry &&
                    conversations.selectedConversation?.entries.last?.status == .refused &&
                    ContinuousClock.now < $0.deadline && $0.current() && $0.compare(replacement) && $0.current()
            } == true
        let unavailable = "Draft correction unavailable. Nothing was sent."
        draft.notice = unavailable
        statusLine = unavailable
        guard matched, let pending, let comparison = pending.comparison,
              let conn = connection, let gate = authority, conn.authority === gate else { return true }
        draftCheckTask = Task { @MainActor [weak self, weak conn, weak gate] in
            guard let self, let conn, let gate else { return }
            let reviewing = "Review the proposed correction in the private card. Nothing will be typed."
            let current: @MainActor () -> Bool = { [weak self] in
                guard let self else { return false }
                let notice = self.draftQuestion?.insertionID != nil ? Self.insertionNotice :
                    (self.draftQuestion == nil ? unavailable : reviewing)
                return !Task.isCancelled && self.connection === conn && self.authority === gate && !conn.isHistoryOnly &&
                    self.draft.revision == revision && self.draft.isTypedSubmission(text) &&
                    self.draft.text.utf8.elementsEqual(text.utf8) && self.draft.followUpReview == nil &&
                    self.draft.spokenRequest == nil && !self.reviewedVoice.isActive && self.voiceDraftReview.stage == .idle &&
                    self.activeEntryID == pending.entry &&
                    self.conversations.selectedConversation?.entries.last?.id == pending.entry &&
                    self.conversations.selectedConversation?.entries.last?.status == .refused &&
                    self.draft.notice == notice && self.statusLine == notice &&
                    !self.liveEnabled && !self.isLiveStreaming && !self.external && !self.conversations.isPrivate &&
                    self.activeMode == .drive && !self.isRunning && !self.taskStarted && self.currentTurn == nil &&
                    self.grant == nil && !self.nativeActionPending && self.pendingApproval == nil &&
                    self.correctionPhase == .idle && self.pausedTask == nil && self.historyCheck == nil &&
                    self.pendingMotion == nil && self.pendingDraftCorrection == nil &&
                    self.composerFocused && pending.current()
            }
            let question = await comparison.confirmBlank(on: conn, current: current)
            guard !Task.isCancelled else { return }
            self.draftCheckTask = nil
            guard let question, question.current, current(), let detector = self.takeoverDetector,
                  Self.draftReplacement(text)?.utf8.elementsEqual(question.literal.utf8) == true,
                  ApprovalText.exact(question.literal).utf8.elementsEqual(question.literal.utf8) else {
                question?.invalidate()
                return
            }
            self.draftQuestion = question
            self.draft.notice = reviewing
            self.statusLine = reviewing
            self.presentDraftReview(question, detector: detector, revision: revision, current: current) { [weak self] reviewed in
                guard let self else { return }
                let line = reviewed ? "Correction reviewed. Nothing was sent or changed." : unavailable
                if self.draft.notice == reviewing { self.draft.notice = line }
                if self.statusLine == reviewing { self.statusLine = line }
            }
        }
        return true
    }

    private func presentDraftReview(_ question: DraftCorrectionReview, detector: HumanTakeoverDetector,
                                    revision: UUID, current: @escaping @MainActor () -> Bool,
                                    completion: @escaping @MainActor (Bool) -> Void) {
        let card = ApprovalCard(situation: .draftCorrection(question.literal), app: "TextEdit",
                                window: "Original unsaved document (window \(question.windowID))")
        var registration: UUID?
        let valid: @MainActor () -> Bool = { [weak self, weak question] in
            question != nil && current() && self?.draftQuestion === question &&
                self?.takeoverDetector === detector && detector.isArmed
        }
        draftReviewPanel.present(card, deadline: question.deadline, editCurrent: {
            valid() && question.current
        }, beforeShowing: { window in
            guard valid(), question.current else { return false }
            registration = detector.openReview(window: window, overlay: nil)
            return true
        }) { [weak self] answer in
            if let registration { detector.cancelReview(registration) }
            guard let self, self.draftQuestion === question else { return }
            // Acknowledgment only. This answer must never authorize insertion.
            let reviewed = answer == .checked && question.finishReview(on: self.executor, revision: revision, current: valid)
            guard self.draftQuestion === question else { return }
            if reviewed, let id = question.insertionID, registration != nil {
                self.presentDraftInsertion(question, id: id, detector: detector, current: valid)
            } else {
                self.draftQuestion = nil
                completion(reviewed)
            }
        }
    }

    private static let insertionNotice = "Choose Insert once or Cancel in the private TextEdit card."

    private func presentDraftInsertion(_ question: DraftCorrectionReview, id: UUID, detector: HumanTakeoverDetector,
                                       current: @escaping @MainActor () -> Bool) {
        let card = ApprovalCard(situation: .insertCorrection(question.literal), app: "TextEdit",
                                window: "Original unsaved document (window \(question.windowID))")
        let valid = { current() && question.current && question.insertionID == id }
        draft.notice = Self.insertionNotice
        statusLine = Self.insertionNotice
        draftReviewPanel.present(card, deadline: question.deadline, editCurrent: valid, beforeShowing: { window in
            guard valid(), self.draftPointer == nil else { return false }
            self.draftPointer = ApprovalPointer(detector: detector, window: window, overlay: nil) {}
            return true
        }) { [weak self] answer in
            guard let self, self.draftQuestion === question else { return }
            guard answer == .allowed, valid(), let pointer = self.draftPointer,
                  case .insertCorrection(let displayed) = card.situation else {
                return self.finishDraftInsertion(question, outcome: .notSent)
            }
            pointer.allow(deadline: question.deadline) { [weak self, weak pointer] ready in
                guard let self, let pointer, self.draftPointer === pointer, self.draftQuestion === question else { return }
                let result = ready && valid()
                    ? question.insertOnce(id: id, revision: self.draft.revision, displayed: displayed)
                    : .notSent
                self.finishDraftInsertion(question, outcome: result)
            }
        }
    }

    func finishDraftInsertion(_ question: DraftCorrectionReview, outcome: DraftCorrectionReview.Outcome) {
        guard draftQuestion === question else { return }
        draftPointer?.cancel()
        draftPointer = nil
        draftQuestion = nil
        let line = switch outcome {
        case .notSent: "Correction not inserted."
        case .verified: "Correction inserted and verified in TextEdit."
        case .uncertain: "TextEdit may have changed. Check the document. Pip won’t retry."
        }
        if draft.notice == Self.insertionNotice { draft.notice = line }
        if statusLine == Self.insertionNotice { statusLine = line }
    }
}
