import CanopyBrainClient
import Foundation

@MainActor
final class PendingDraftCorrection {
    let entry: UUID
    let revision: UUID
    let compare: @MainActor () -> Bool

    init(entry: UUID, revision: UUID, compare: @escaping @MainActor () -> Bool) {
        self.entry = entry
        self.revision = revision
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
        let pending = PendingDraftCorrection(entry: turn.entryID, revision: draft.revision) {
            [weak self, weak conn, weak gate, weak executor, weak detector] in
            guard let self, let conn, let gate, let executor, let detector else { return false }
            @MainActor func current() -> Bool {
                self.accessibilityAllowed() && self.inputMonitoringAllowed() &&
                    self.connection === conn && self.connectionState == .connected && self.authority === gate &&
                    self.executor === executor && self.takeoverDetector === detector && !gate.takeoverVetoed &&
                    self.observationGeneration == observed && self.boundTarget == target && self.targetIsCurrent &&
                    self.actionScopeIsCurrent(scope) && self.generalAccess().sessionAllowed
            }
            return current() && comparison.consume() && current()
        }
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
        pendingDraftCorrection = nil
        currentTurn?.invalidateDraftComparison()
        pendingMotion = nil
    }

    /// No approval or distinct correction command exists yet. Even a match ends locally.
    func handleDraftCorrection(_ text: String, typed: Bool) -> Bool {
        let pending = pendingDraftCorrection
        pendingDraftCorrection = nil
        currentTurn?.draftComparison = nil
        guard Self.draftCorrectionRequested(text) else { return false }
        let conflicting = pendingMotion != nil
        pendingMotion = nil
        let matched = !conflicting && typed && draft.isTypedSubmission(text) && draft.text.utf8.elementsEqual(text.utf8) &&
            Self.draftReplacement(text) != nil && draft.followUpReview == nil && draft.spokenRequest == nil &&
            !liveEnabled && !isLiveStreaming && !external && !conversations.isPrivate && activeMode == .drive &&
            !isRunning && !taskStarted && currentTurn == nil && grant == nil && !nativeActionPending &&
            pendingApproval == nil && correctionPhase == .idle && pausedTask == nil && historyCheck == nil &&
            pending.map {
                $0.revision != draft.revision && $0.entry == activeEntryID &&
                conversations.selectedConversation?.entries.last?.id == $0.entry &&
                conversations.selectedConversation?.entries.last?.status == .refused && $0.compare()
            } == true
        draft.notice = matched
            ? "The original draft is still blank. Correction approval is unavailable. Nothing was sent."
            : "Draft correction unavailable. Nothing was sent."
        statusLine = draft.notice
        return true
    }
}
