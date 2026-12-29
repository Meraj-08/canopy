import CanopyBrainClient
import CanopyOverlay
import CanopySpeech
import Foundation

struct HUDConversationBubble: Equatable {
    let id: UUID
    let text: String
    let fullText: String
    let isStreaming: Bool

    // Filter the entire input before cutting the preview. A partial credential
    // at the cutoff must not escape the existing redaction rules.
    init?(id: UUID, text: String, isStreaming: Bool = false) {
        guard text.utf8.count <= 32_768 else { return nil }
        let result = PromptInjectionFilter().sanitizeUntrusted(text)
        guard !result.detectedInjection else { return nil }
        let filtered = result.sanitizedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !filtered.isEmpty else { return nil }
        let limit = 2_048
        self.id = id
        self.fullText = filtered
        self.isStreaming = isStreaming
        if filtered.count <= limit {
            self.text = filtered
        } else if isStreaming {
            self.text = "…" + filtered.suffix(limit)
        } else {
            self.text = filtered.prefix(limit) + "…"
        }
    }
}

extension LiveSessionController {
    var conversationBubbleText: String? {
        if let streamingReply { return streamingReply }
        if let reply = companion.conversationReply { return reply }
        if case .ended(.reply(let reply)) = taskState, statusLine == reply { return reply }
        return nil
    }

    func compactConversationBubble(dismissed: UUID?) -> HUDConversationBubble? {
        let isStreaming = streamingReply != nil
        let activity = hudActivity()
        // Keeping the same recording open for follow-ups must not hide its answer.
        let listeningToFollowUp = hudLiveMic && voiceHandoff == nil && pausedTask == nil &&
            (activity == .listening || activity == .microphone) && !isRunning &&
            activeEntryID != nil && activeEntryID == liveVoiceEntryID && draft.pendingTranscript == nil &&
            !reviewedVoice.isActive
        guard hudVisible != false, !conversations.isPrivate, pipWatch.screen == nil,
              executor?.hasSensitiveContent != true,
              listeningToFollowUp || !activity.hidesConversationBubble(
                isStreaming: isStreaming, voice: reviewedVoice.activity, localVoiceAvailable: hudLocalVoiceAvailable),
              let id = activeEntryID, id != dismissed, id != hiddenConversationReplyID,
              companion.state != .stopped,
              let text = conversationBubbleText,
              currentTurn?.entryID == id || conversations.selectedConversation?.entries.contains(where: {
                  $0.id == id && ($0.status == .completed || $0.status == .preview)
              }) == true else { return nil }
        return HUDConversationBubble(id: id, text: text, isStreaming: isStreaming)
    }

    func replyReference(for id: UUID) -> CGRect? {
        guard id == activeEntryID, activeMode == .guide, !external, !conversations.isPrivate,
              guidanceProbeIsCurrent, executor?.captureHeld != true, executor?.scopeRevoked != true,
              executor?.hasSensitiveContent != true else { return nil }
        return overlayController.conversationReference(for: id)
    }

    var conversationBubbleTargetSource: ConversationBubbleTargetSource {
        ConversationBubbleTargetSource(overlayFrame: overlayController.conversationTargetFrame,
                                       hasBoundTarget: boundTarget?.window != nil)
    }

    /// Recheck the already bound window without refreshing its observation or granting authority.
    var conversationBubbleTargetAXFrame: CGRect? {
        guard let executor, let boundTarget, guidanceProbeIsCurrent,
              executor.diagnosticObservation(background: activeMode == .background) == boundTarget,
              executor.currentCaptureBinding.isActionable else { return nil }
        return executor.overlayTarget(background: activeMode == .background)?.frame
    }
}
