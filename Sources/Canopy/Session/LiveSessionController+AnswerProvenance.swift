import CanopyBrainClient
import Foundation

extension LiveSessionController {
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
