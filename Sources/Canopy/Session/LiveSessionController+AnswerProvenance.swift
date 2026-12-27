import CanopyBrainClient
import Foundation

extension LiveSessionController {
    /// The caller has delivered the native result and rechecked the same window.
    func recordDeliveredAnswerObservation(_ result: DesktopResult, for action: DesktopAction, at date: Date = .now) {
        // The local Undo button does not start a handoff. The native executor
        // verifies its inverse against the original window placement.
        let undoesPlacement = action.kind == "move_window" && action.args.position == "undo"
        guard taskStarted, activeMode == .drive || activeMode == .background,
              !external, !conversations.isPrivate, lesson == nil, lessonResume == nil,
              !lastGoalText.isEmpty || undoesPlacement else { return }
        currentTurn?.recordVerifiedObservation(result, kind: action.kind, at: date)
    }

    func routeAnswerProvenance(_ text: String) -> Bool? {
        guard AnswerProvenance.isQuestion(text) else { return nil }
        guard !external, currentTurn == nil, pendingApproval == nil, pausedTask == nil,
              draft.pendingTranscript == nil, !liveEnabled, !isLiveStreaming else { return false }
        defer { leavePlanOnly() }
        let evidence = currentAnswerProvenance
        showLocalMemoryReply(evidence.explanation, sources: evidence)
        return true
    }

    func recordCompletedAnswerSources(event: BrainServerEvent, verifiedAt: Date?, notes: AnswerProvenance.AppNotesUse?,
                                      unresolved: Bool) {
        guard !conversations.isPrivate, !external, !unresolved else {
            answerProvenance = AnswerProvenance()
            return
        }
        switch (event, taskView.state) {
        case (_, .ended(.checked)):
            answerProvenance = AnswerProvenance(verifiedAt: verifiedAt, appNotes: notes)
        case (.plannerResult, .ended(.reply)):
            answerProvenance = AnswerProvenance(appNotes: notes)
        default:
            answerProvenance = AnswerProvenance()
        }
    }

    private var currentAnswerProvenance: AnswerProvenance {
        guard !conversations.isPrivate, !external else { return AnswerProvenance() }
        var evidence = answerProvenance
        if !evidence.records.isEmpty {
            guard conversations.loadState == .readable, conversations.ownsHistory, conversations.failure == nil,
                  !conversations.unsavedFinish,
                  (try? conversations.taskRevision()) != nil,
                  evidence.records.allSatisfy(recordStillExists) else { return AnswerProvenance() }
        }
        if evidence.appNotes?.revision != appNotes.revision {
            evidence.appNotes = nil
        }
        return evidence
    }

    private func recordStillExists(_ record: AnswerProvenance.Record) -> Bool {
        conversations.conversations.first { $0.id == record.conversationID }?.entries.contains {
            $0.id == record.entryID && $0.status != .running
        } == true
    }
}
