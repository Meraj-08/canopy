import CanopyBrainClient
import Foundation

/// A short-lived constraint on the draft, never a permit. Keep the current
/// window and a revision, not a snapshot of history, AX contents or authority.
struct TaskFollowUpReview {
    let request: TaskFollowUp
    let target: DesktopTarget
    let conversationID: UUID
    let revision: Data
    let mode: BrainExecutionMode
    let expires: ContinuousClock.Instant
}

extension LiveSessionController {
    func routeTaskFollowUp(_ text: String, mode: BrainExecutionMode, typed: Bool) -> Bool? {
        guard let request = TaskFollowUp(text) else { return nil }
        guard typed, draft.isTypedSubmission(draft.text), mode == activeMode,
              draft.text.trimmingCharacters(in: .whitespacesAndNewlines) == text else {
            return declineFollowUp("Type the task you want to continue in this chat.")
        }
        _ = stageFollowUp(request)
        // Preserve both the replacement draft and any clarification. In
        // particular, do not recursively submit the expansion.
        return false
    }

    /// Restart discovery calls this after explicit selection of a saved entry.
    /// True means only that the user has a new draft to review.
    func stageTaskContinuation(entryID: UUID) -> Bool {
        guard draft.text.isEmpty else { return false }
        return stageFollowUp(.continuation(entryID))
    }

    private var canReviewFollowUp: Bool {
        canRecord && !isLiveStreaming && !external && !draft.reviewingVoice &&
        lesson == nil && lessonResume == nil && currentTurn == nil && grant == nil && pendingApproval == nil && pausedTask == nil &&
        correctionPhase == .idle && !backgroundSchedule.running &&
        !conversations.isPrivate && conversations.ownsHistory && !conversations.unsavedFinish &&
        conversations.failure == nil && conversations.loadState == .readable
    }

    private func stageFollowUp(_ request: TaskFollowUp) -> Bool {
        guard canReviewFollowUp, let chat = conversations.selectedConversation,
              let revision = try? conversations.taskRevision() else {
            return declineFollowUp("I need a saved chat and an idle session. Describe the next task explicitly.")
        }
        switch request.resolve(in: chat.entries, now: historyQueryNow(), calendar: historyQueryCalendar ?? .current) {
        case .ask(let question): return declineFollowUp(question)
        case .review(let goal, let explanation):
            guard let target = foreground(), target.window != nil else {
                return declineFollowUp("Focus the intended window and ask again.")
            }
            if goal.hasPrefix("In Mail,"), target.bundle != "com.apple.mail" {
                return declineFollowUp("Focus the intended Mail window and ask again.")
            }
            guard admitRequest(goal) else { return false }
            draft.load(goal)
            draft.followUpReview = TaskFollowUpReview(request: request, target: target, conversationID: chat.id,
                revision: revision, mode: activeMode, expires: .now.advanced(by: .seconds(300)))
            draft.notice = explanation + " Nothing has been sent."
            return true
        }
    }

    /// Check against the exact target about to enter normal admission and
    /// observation. Even a retry must still be anchored to this draft and chat.
    func acceptsFollowUp(_ text: String, target: DesktopTarget?, mode: BrainExecutionMode,
                         ordinarySubmission: Bool) -> Bool {
        guard let review = draft.followUpReview else {
            // Special routes skip the local query dispatcher.
            return ordinarySubmission || TaskFollowUp(text) == nil
        }
        guard ordinarySubmission, canReviewFollowUp, mode == review.mode, mode == activeMode,
              target == review.target, ContinuousClock.now < review.expires,
              let chat = conversations.selectedConversation, chat.id == review.conversationID,
              (try? conversations.taskRevision()) == review.revision,
              case .review(let goal, _) = review.request.resolve(in: chat.entries, now: historyQueryNow(),
                                                               calendar: historyQueryCalendar ?? .current),
              draft.text.trimmingCharacters(in: .whitespacesAndNewlines) == text,
              review.request.accepts(text, proposed: goal) else {
            return declineFollowUp("The reviewed task, window or chat changed. Clear the draft and ask again.")
        }
        if text.hasPrefix("In Mail,"), mode != .dryRun,
           mode != .drive || !preferences.effective.confirmations {
            return declineFollowUp("Mail requires Act mode with confirmations enabled. Clear the draft and ask again.")
        }
        return true
    }

    private func declineFollowUp(_ message: String) -> Bool {
        statusLine = message
        draft.notice = message
        return false
    }
}
