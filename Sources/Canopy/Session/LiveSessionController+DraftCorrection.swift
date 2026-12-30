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
        draftCheckTask = nil
        pendingDraftCorrection = nil
        currentTurn?.invalidateDraftComparison()
        pendingMotion = nil
    }

    /// Never route a correction to the planner, even if the local or remote check fails.
    func handleDraftCorrection(_ text: String, typed: Bool) -> Bool {
        draftCheckTask = nil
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
            defer { if !Task.isCancelled { self.draftCheckTask = nil } }
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.connection === conn && self.authority === gate && !conn.isHistoryOnly &&
                    self.draft.revision == revision && self.draft.isTypedSubmission(text) &&
                    self.draft.text.utf8.elementsEqual(text.utf8) && self.draft.followUpReview == nil &&
                    self.draft.spokenRequest == nil && !self.reviewedVoice.isActive && self.voiceDraftReview.stage == .idle &&
                    self.activeEntryID == pending.entry &&
                    self.conversations.selectedConversation?.entries.last?.id == pending.entry &&
                    self.conversations.selectedConversation?.entries.last?.status == .refused &&
                    self.draft.notice == unavailable && self.statusLine == unavailable &&
                    !self.liveEnabled && !self.isLiveStreaming && !self.external && !self.conversations.isPrivate &&
                    self.activeMode == .drive && !self.isRunning && !self.taskStarted && self.currentTurn == nil &&
                    self.grant == nil && !self.nativeActionPending && self.pendingApproval == nil &&
                    self.correctionPhase == .idle && self.pausedTask == nil && self.historyCheck == nil &&
                    self.pendingMotion == nil && self.pendingDraftCorrection == nil &&
                    self.composerFocused && pending.current()
            }
            guard await comparison.confirmBlank(on: conn, current: current) else { return }
            self.draft.notice = "The original draft was blank when checked. Correction approval is unavailable. Nothing was sent."
            self.statusLine = self.draft.notice
        }
        return true
    }
}
