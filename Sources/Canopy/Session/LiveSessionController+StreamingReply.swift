import CanopyBrainClient
import Foundation

extension LiveSessionController {
    struct ReplyTurn {
        // A fresh opaque ID, unrelated to the saved conversation or any execution grant.
        var id = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        var sequence = 0
    }

    func receiveStreamingReply(_ partial: AssistantPartial) {
        guard var turn = replyTurn,
              partial.id.uuidString.lowercased().replacingOccurrences(of: "-", with: "") == turn.id,
              partial.sequence > turn.sequence else { return }
        guard isRunning, taskStarted, taskState == .working, hudVisible != false,
              let currentTurn, currentTurn.entryID == activeEntryID, !currentTurn.usedAppNotes,
              correctionPhase == .idle, interruptedEdit == nil, lesson == nil, lessonResume == nil,
              !external, activeMode != .background, !nativeActionPending, pendingApproval == nil,
              authority?.isActive == true, targetIsCurrent, executor?.hasSensitiveContent != true,
              executor?.captureHeld != true, executor?.scopeRevoked != true,
              !partial.text.isEmpty, streamingReply.map({ partial.text.hasPrefix($0) }) ?? true else {
            clearStreamingReply()
            return
        }
        turn.sequence = partial.sequence
        replyTurn = turn
        streamingReply = partial.text

        // Only the overlay copy carries the draft. Keep durable status and
        // conversation events untouched until the authoritative task result.
        var preview = companion
        preview.transition(to: .thinking, text: replyDisplayText(partial.text, streaming: true))
        overlayController.update(annotations: annotationStore.items, companion: preview)
    }

    func clearStreamingReply() {
        replyTurn = nil
        guard streamingReply != nil else { return }
        streamingReply = nil
        overlayController.update(annotations: annotationStore.items, companion: companion)
    }
}
