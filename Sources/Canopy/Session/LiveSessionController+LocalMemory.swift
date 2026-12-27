import CanopyBrainClient
import Combine
import Foundation

extension LiveSessionController {
    /// Only terminal, local requests belong here. A staged action must go through
    /// normal desktop admission on its next, explicit submission.
    static func isLocalMemoryQuery(_ text: String) -> Bool {
        MemoryMutation.parse(text) != nil || HistoricalTaskQuery(text) != nil
            || LocalTaskRetrieval.topic(in: text) != nil || LocalCapabilityQuestion(text) != nil
    }

    func requiresLocalMemoryReply(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // An actual paused task owns Resume, including its review requirements.
        if pausedTask != nil, trimmed.lowercased() == "resume" { return false }
        if memoryMutationPreview != nil, MemoryMutation.parse(trimmed, reviewing: true) != nil { return true }
        return Self.isLocalMemoryQuery(trimmed)
    }

    /// Ordered local handlers return nil to pass, true to consume or false to keep the draft.
    /// A local answer grants no task, observation, continuation or execution authority.
    func routeLocalMemoryQuery(_ text: String, mode: BrainExecutionMode, typed: Bool) -> Bool? {
        if let handled = routeLocalMemoryMutation(text, mode: mode, typed: typed) { return handled }
        if let handled = routeHistoricalTaskQuery(text) { return handled }
        historyQueryDay = nil
        if let handled = routeLocalTaskSearch(text, mode: mode, typed: typed) { return handled }
        return routeLocalCapabilityQuestion(text)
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
        showLocalMemoryReply(answer.message)
        return true
    }

    /// Display only. Saving another turn would preserve copies after source deletion
    /// and make the next history search find its own answer.
    func showLocalMemoryReply(_ message: String) {
        continuity = nil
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
