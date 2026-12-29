import AppKit
import CanopyBrainClient
import Foundation

/// A short-lived constraint on the draft, never a permit. Keep the current
/// window and a revision, not a snapshot of history, AX contents or authority.
struct TaskFollowUpReview {
    let request: TaskFollowUp
    let target: DesktopTarget
    let conversationID: UUID
    let latestEntryID: UUID
    let revision: Data
    let mode: BrainExecutionMode
    let expires: ContinuousClock.Instant
    /// Live control identity staged from a single grounded Guide annotation.
    var groundedGuide: GroundedGuideControl? = nil
    var groundedGuideGoal: String? = nil
    var groundedGeneration: Int? = nil
    var invalidated = false
}

extension LiveSessionController {
    func routeTaskFollowUp(_ text: String, mode: BrainExecutionMode, typed: Bool) -> Bool? {
        guard let request = TaskFollowUp(text) else { return nil }
        if case .keepNewest(let count) = request {
            guard draft.editedFollowUp, canReviewFollowUp, draft.text.trimmingCharacters(in: .whitespacesAndNewlines) == text,
                  let review = draft.followUpReview, review.request == .organizeYesterday,
                  let proposed = reviewedGoal(review, target: foreground(), mode: mode),
                  let corrected = TaskFollowUp.changingKeepCount(count, in: proposed), admitRequest(corrected) else {
                return declineFollowUp("I need a current Mail proposal in the same window. Review the search and try again.")
            }
            // Preserve the original deadline and window. This is never a submit.
            draft.text = corrected
            draft.notice = "Review the updated number to keep, search and account. Nothing has been sent."
            return false
        }
        guard typed, draft.isTypedSubmission(draft.text), mode == activeMode,
              draft.text.trimmingCharacters(in: .whitespacesAndNewlines) == text else {
            return declineFollowUp("Type the task you want to continue in this chat.")
        }
        if request == .changeReport {
            guard draft.followUpReview == nil else {
                return declineFollowUp("Clear the pending proposal before asking about the last task.")
            }
            defer { leavePlanOnly() }
            let report = canReviewFollowUp ? TaskFollowUp.archiveReport(in: conversations, now: historyQueryNow()) : nil
            if let report {
                showLocalMemoryReply(report.message, sources: AnswerProvenance(records: [report.source]))
            } else {
                showLocalMemoryReply("I couldn’t verify exact changes for the last task in this chat.")
            }
            return true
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
              let latestEntryID = chat.entries.last?.id, let revision = try? conversations.taskRevision() else {
            return declineFollowUp("I need a saved chat and an idle session. Describe the next task explicitly.")
        }
        if request == .proceed, !annotationStore.items.isEmpty {
            return stageGroundedGuideFollowUp(request, chat: chat, latestEntryID: latestEntryID, revision: revision)
        }
        switch request.resolve(in: chat.entries, now: historyQueryNow(), calendar: historyQueryCalendar ?? .current) {
        case .ask(let question): return declineFollowUp(question)
        case .review(let goal, let explanation):
            let needsMail = goal.hasPrefix("In Mail,")
            guard let target = foreground(), target.window != nil, !needsMail || target.bundle == "com.apple.mail" else {
                draft.needsFollowUpWindow = true
                let window = needsMail ? "Mail window" : "window"
                return declineFollowUp("Focus the intended \(window), then open Pip there and submit this draft for review.")
            }
            guard admitRequest(goal) else { return false }
            draft.load(goal)
            draft.followUpReview = TaskFollowUpReview(request: request, target: target, conversationID: chat.id,
                latestEntryID: latestEntryID, revision: revision, mode: activeMode, expires: .now.advanced(by: .seconds(300)))
            draft.notice = explanation + " Nothing has been sent."
            return true
        }
    }

    /// Outside a lesson, turn one current, user-visible, element-grounded Guide highlight into a
    /// reviewable Act draft. Never clicks, switches modes, or escalates from stale/ambiguous targets.
    private func stageGroundedGuideFollowUp(
        _ request: TaskFollowUp,
        chat: Conversation,
        latestEntryID: UUID,
        revision: Data
    ) -> Bool {
        annotationStore.pruneExpired(now: Date().timeIntervalSince1970)
        guard !annotationStore.items.isEmpty else {
            invalidateGuidance()
            return declineFollowUp("The highlighted target expired. Focus the window and guide again.")
        }
        guard let target = foreground(), target.window != nil,
              let bound = boundTarget, bound == target,
              guidanceObservationIsCurrent(),
              executor?.hasSensitiveContent != true,
              executor == nil || executor?.observedTarget == bound else {
            invalidateGuidance()
            return declineFollowUp("The highlighted target changed or is no longer visible. Focus the window and guide again.")
        }
        let refs = Set(annotationStore.items.compactMap(\.elementRef))
        guard !annotationStore.items.contains(where: { $0.elementRef == nil }),
              refs.count == 1, let ref = refs.first else {
            return declineFollowUp("More than one target or an ungrounded area is highlighted. Tell me which control to press.")
        }
        guard let control = guidanceControl(ref),
              control.isCurrent(in: target),
              let cleanLabel = ApprovalText.line(control.label) else {
            invalidateGuidance()
            return declineFollowUp("The highlighted control moved, changed, or is unavailable. Focus the window and guide again.")
        }
        let appName = Self.groundedGuideAppName(for: target)
        let goal = "Press \(ApprovalText.quoted(cleanLabel)) in \(appName)"
        guard admitRequest(goal) else { return false }
        draft.load(goal)
        draft.followUpReview = TaskFollowUpReview(
            request: request,
            target: target,
            conversationID: chat.id,
            latestEntryID: latestEntryID,
            revision: revision,
            mode: .drive,
            expires: followUpNow().advanced(by: .seconds(120)),
            groundedGuide: control,
            groundedGuideGoal: goal,
            groundedGeneration: generation,
            invalidated: false
        )
        let stepHint = preferences.effective.driveConsent
            ? "Switch to Act before pressing Start."
            : "Switch to Act and turn on pointer and keyboard in Settings > Advanced before pressing Start."
        let notice = "Review this step for \(appName). \(stepHint) Nothing has been sent."
        statusLine = notice
        draft.notice = notice
        return true
    }

    private static func groundedGuideAppName(for target: DesktopTarget) -> String {
        if let name = NSRunningApplication(processIdentifier: target.pid)?.localizedName?
            .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return name
        }
        let tail = target.bundle.split(separator: ".").last.map(String.init) ?? target.bundle
        return tail.isEmpty ? "this app" : tail
    }

    private func reviewedGoal(_ review: TaskFollowUpReview, target: DesktopTarget?, mode: BrainExecutionMode) -> String? {
        guard !review.invalidated,
              canReviewFollowUp, mode == review.mode, mode == activeMode,
              let target, target == review.target, followUpNow() < review.expires,
              let chat = conversations.selectedConversation, chat.id == review.conversationID,
              chat.entries.last?.id == review.latestEntryID, (try? conversations.taskRevision()) == review.revision else {
            return nil
        }
        if let groundedControl = review.groundedGuide, let groundedGoal = review.groundedGuideGoal {
            guard review.groundedGeneration == generation,
                  groundedControl.isCurrent(in: target) else { return nil }
            return groundedGoal
        }
        guard case .review(let goal, _) = review.request.resolve(in: chat.entries, now: historyQueryNow(),
                                                                 calendar: historyQueryCalendar ?? .current) else {
            return nil
        }
        return goal
    }

    /// Fast O(1) validity check for continuous consent polling while an approval dialog is open.
    var groundedGuideStillValid: Bool {
        guard let active = activeGroundedGuide else { return true }
        return active.generation == generation && followUpNow() < active.deadline
    }

    /// Re-verifies the live grounded Guide control right before sending a task or executing native input.
    func validateActiveGroundedGuide(target: DesktopTarget?, action: DesktopAction? = nil) -> Bool {
        guard let active = activeGroundedGuide else { return true }
        guard active.generation == generation,
              let target,
              followUpNow() < active.deadline,
              active.control.isCurrent(in: target) else {
            activeGroundedGuide = nil
            emergencyStop(reason: "The highlighted control changed or expired before starting. Focus the window and guide again.")
            return false
        }
        if let action {
            guard ["ax_press", "click"].contains(action.kind),
                  let ref = action.element,
                  groundedControlMatches(ref, active.control) else {
                activeGroundedGuide = nil
                emergencyStop(reason: "The action target did not match the highlighted control. Focus the window and guide again.")
                return false
            }
        }
        return true
    }

    /// Check against the exact target about to enter normal admission and
    /// observation. Even a retry must still be anchored to this draft and chat.
    func acceptsFollowUp(_ text: String, target: DesktopTarget?, mode: BrainExecutionMode,
                         ordinarySubmission: Bool) -> Bool {
        guard let review = draft.followUpReview else { return true }
        if review.groundedGuide != nil {
            if !review.invalidated, mode != review.mode, mode == activeMode,
               review.groundedGeneration == generation,
               let target, target == review.target, followUpNow() < review.expires,
               review.groundedGuide?.isCurrent(in: target) == true {
                if mode == .background {
                    return declineFollowUp("Turn on pointer and keyboard in Settings > Advanced to run this step, or clear the draft and guide again.")
                }
                return declineFollowUp("Switch to Act to run this step, or clear the draft and guide again.")
            }
            guard ordinarySubmission, let goal = reviewedGoal(review, target: target, mode: mode),
                  draft.text.trimmingCharacters(in: .whitespacesAndNewlines) == text,
                  text == goal else {
                draft.followUpReview?.invalidated = true
                return declineFollowUp("The highlighted control changed, expired, or stopped. Clear the draft, focus the window, and guide again.")
            }
            return true
        }
        guard ordinarySubmission, let goal = reviewedGoal(review, target: target, mode: mode),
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
