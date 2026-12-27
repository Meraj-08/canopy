import CanopyBrainClient
import Combine
import Foundation

extension LiveSessionController {
    /// Only terminal, local requests belong here. A staged action must go through
    /// normal desktop admission on its next, explicit submission.
    static func isLocalMemoryQuery(_ text: String) -> Bool {
        MemoryMutation.parse(text) != nil ||
            AnswerProvenance.isQuestion(text) || HistoricalTaskQuery(text) != nil || LocalTaskRetrieval.topic(in: text) != nil
            || LocalCapabilityQuestion(text) != nil || TaskFollowUp(text) != nil
            || RestartRecoveryRequest(text) != nil
    }

    func requiresLocalMemoryReply(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Keep all checkpoint resume commands on the live correction path for review and expiry.
        if pausedTask != nil, LiveCorrectionCommand(trimmed, recognizesCorrection: Self.isMidTaskCorrection) == .resume {
            return false
        }
        if memoryMutationPreview != nil, MemoryMutation.parse(trimmed, reviewing: true) != nil { return true }
        if let request = RestartRecoveryRequest(trimmed) {
            return shouldOfferRestartRecovery(for: request) || TaskFollowUp(trimmed) != nil
        }
        return Self.isLocalMemoryQuery(trimmed)
    }

    /// Ordered local handlers return nil to pass, true to consume or false to keep the draft.
    /// A local answer grants no task, observation, continuation or execution authority.
    func routeLocalMemoryQuery(_ text: String, mode: BrainExecutionMode, typed: Bool) -> Bool? {
        if let handled = routeLocalMemoryMutation(text, mode: mode, typed: typed) { return handled }
        if let handled = routeRestartRecoveryQuery(text, mode: mode, typed: typed) {
            historyQueryDay = nil
            return handled
        }
        if let handled = routeAnswerProvenance(text) { return handled }
        if let handled = routeHistoricalTaskQuery(text) { return handled }
        historyQueryDay = nil
        if let handled = routeLocalTaskSearch(text, mode: mode, typed: typed) { return handled }
        if let handled = routeLocalCapabilityQuestion(text) { return handled }
        return routeTaskFollowUp(text, mode: mode, typed: typed)
    }

    private func routeHistoricalTaskQuery(_ text: String) -> Bool? {
        guard let query = HistoricalTaskQuery(text) else { return nil }
        let previous = historyQueryDay
        historyQueryDay = nil
        defer { leavePlanOnly() }
        guard !conversations.isPrivate else {
            showLocalMemoryReply("Saved history is unavailable in Private mode.")
            return true
        }
        guard let day = query.day(now: historyQueryNow(), calendar: historyQueryCalendar ?? .current,
                                  previous: previous) else {
            showLocalMemoryReply("Which day should I search? Try “What did we do yesterday in Mail?”")
            return true
        }
        guard let answer = query.answer(for: day, in: conversations) else {
            showLocalMemoryReply("I couldn’t check saved history. Reload History and try again.")
            return true
        }
        historyQueryDay = day
        let records = answer.matches.map {
            AnswerProvenance.Record(conversationID: $0.conversationID, entryID: $0.entryID, date: $0.createdAt)
        }
        showLocalMemoryReply(answer.message, sources: AnswerProvenance(records: records))
        return true
    }

    /// Display only. Saving another turn would preserve copies after source deletion
    /// and make the next history search find its own answer.
    func showLocalMemoryReply(_ message: String, sources: AnswerProvenance = AnswerProvenance()) {
        continuity = nil
        answerProvenance = conversations.isPrivate ? AnswerProvenance() : sources
        if let preview = memoryMutationPreview, preview.message != message { memoryMutationPreview = nil }
        activeEntryID = nil
        targetBundle = nil
        taskView = TaskView(state: .ended(.reply(message)))
        statusLine = message
        companion.displayReply(message, listening: isLiveStreaming)
        let changes = conversations.objectWillChange.merge(with: appNotes.objectWillChange)
        localMemoryDisplay = changes.first().sink { [weak self] _ in
            guard let self else { return }
            self.memoryMutationPreview = nil
            // Drop recovery choices with the history-backed reply.
            if self.restartRecoveryOffer != nil { self.restartRecoveryOffer = nil }
            self.answerProvenance = AnswerProvenance()
            self.clearLocalMemoryReply(matching: message)
        }
    }

    func clearLocalMemoryReply(matching message: String) {
        localMemoryDisplay = nil
        if taskView.state == .ended(.reply(message)) { taskView = TaskView() }
        if statusLine == message { statusLine = "Ready" }
        if companion.statusText == message { companion.transition(to: .idle, text: "Ready") }
    }
}
