import CanopyBrainClient
import Foundation

extension LiveSessionController {
    // The UI consumes facts from admission, action receipts and protocol events.
    // Legacy HUD and voice copy never drive task state.
    func admitRequest(_ text: String) -> Bool {
        guard allowRequest(text) else {
            retireRejectedDraftCorrection(text)
            if !isRunning {
                taskView = TaskView(state: .ended(.notPossible(RequestGuard.refusal)), blocker: .secretInRequest)
            }
            return false
        }
        return true
    }

    static func visibleSteps(_ steps: [TaskStep], running: Bool) -> [TaskStepItem] {
        var shownPending = false
        return steps.enumerated().compactMap { index, step in
            let mark: StepMark
            switch step.state {
            case "verified": mark = .checked
            case "sent": mark = .sent
            case "skipped": mark = .skipped
            case "failed": mark = .failed
            case "uncertain": mark = .unsure
            default:
                if step.done { mark = .checked }
                else if running && !shownPending {
                    shownPending = true
                    mark = .working
                } else { return nil }
            }
            return TaskStepItem(id: index, text: step.request, mark: mark)
        }
    }

    func endTask(_ status: ConversationEntry.Status, summary: String, unresolved: Bool) {
        let end: TaskEnd
        if unresolved || status == .uncertain {
            end = .mayHaveChanged
        } else {
            switch status {
            case .stopped, .interrupted: end = .stopped
            case .preview: end = .reply(summary)
            case .completed:
                end = taskView.steps.contains { $0.mark == .sent || $0.mark == .checked }
                    ? .sentNotChecked : .reply(summary)
            default:
                end = taskView.steps.contains { $0.mark == .checked || $0.mark == .sent }
                    ? .partly : .notPossible(summary)
            }
        }
        taskView.notice = nil
        if draft.notice == Self.unsupportedStrokeLengthClarification {
            draft.notice = ""
        }
        taskView.steps.removeAll { $0.mark == .working }
        taskView.state = .ended(end)
    }

    /// The review and its target were consumed when the prior turn started.
    /// Never turn a history-derived request into plain, retryable input.
    @discardableResult
    func restoreRequestForRetry() -> Bool {
        guard !taskView.requiresFollowUpReview else {
            draft.notice = "This follow-up needs a fresh review. Check the current window and describe the task again."
            return false
        }
        draft.text = taskView.request
        return true
    }

    func applyResult(_ event: BrainServerEvent, status: String, summary: String, unresolved: Bool,
                     hasPendingSteps: Bool, notesActionVerified: Bool) {
        instantReplyEntryID = nil
        if case .plannerResult = event { taskView.usedModel = true }
        guard !unresolved, !taskView.steps.contains(where: { $0.mark == .unsure }) else {
            taskView.state = .ended(.mayHaveChanged)
            return
        }
        if case .taskBlocked(let reason, _) = event { taskView.blocker = reason }
        switch status {
        case "preview", "response": taskView.state = .ended(.reply(summary))
        case "no_model":
            taskView.blocker = preferences.value.retiredModel.map(Blocker.modelRetired) ?? .noModel
            if !external, draft.text.isEmpty { restoreRequestForRetry() }
        case "dispatched", "sent": taskView.state = .ended(.sentNotChecked)
        case "partial", "partly": taskView.state = .ended(.partly)
        case "question": taskView.state = .ended(.question(summary))
        case "verified", "completed":
            let checked: Bool
            if case .instantReply = event { checked = true }
            else { checked = status == "verified" || !verifiedActions.isEmpty || notesActionVerified }
            if checked && !hasPendingSteps && unresolvedActions.isEmpty && taskView.steps.allSatisfy({ $0.mark == .checked }) {
                if case .instantReply = event { instantReplyEntryID = activeEntryID }
                taskView.state = .ended(.checked(summary))
            }
        default: break
        }
    }
}
