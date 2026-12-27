import CanopyBrainClient
import Foundation
import os

/// The user's choice, and what the current connection was started with.
struct LiveViewUse {
    /// Turned off in this run. Holds even when the choice could not be saved.
    var withdrawn = false
    /// The running helper was started for a live view.
    var launched = false
    /// This connection may use it.
    var connected = false
}

extension LiveSessionController {
    private static let liveViewLog = Logger(subsystem: "dev.canopy.Canopy", category: "LiveView")

    /// Offered only where it can work: the user's own OpenAI API model, with pictures already allowed.
    var liveViewOffered: Bool {
        let saved = preferences.effective
        return !preferences.unreadable && !external && !saved.localOnly &&
            saved.integration == BrainIntegrationMode.canopyUsesPlanner.rawValue &&
            LiveView.supports(providers: plannerRoutes.route(pairedRequest: false)) &&
            sharingChoices.allows(.pictures, .openai)
    }

    var liveViewChosen: Bool { preferences.effective.liveView == true && !liveViewUse.withdrawn }
    var wantsLiveView: Bool { liveViewChosen && liveViewOffered }

    /// Turning it on waits for the next connection. Turning it off applies at once, even when it can't be saved.
    @discardableResult
    func setLiveView(_ on: Bool) -> Bool {
        if !on {
            // A connection being made, or a paused task's helper, was started with it.
            let started = wantsLiveView && (pausedTask != nil || connectionAttempt != nil)
            liveViewUse.withdrawn = true
            if started || (liveViewUse.connected && (isRunning || liveEnabled)) {
                emergencyStop(reason: "Pip stopped because you turned off live view")
            } else {
                prepareForLiveView()
            }
        }
        let saved = preferences.update { $0.liveView = on ? true : nil }
        if on && saved { liveViewUse.withdrawn = false }
        objectWillChange.send()
        return saved
    }

    /// A connection keeps the choice it started with. Retire one that no longer matches before the next task.
    func prepareForLiveView() {
        guard connection != nil, !isRunning, !nativeActionPending, currentTurn == nil, grant == nil,
              liveViewUse.launched != wantsLiveView else { return }
        // Gaining it is not worth dropping a window the user is already sharing.
        if wantsLiveView && liveEnabled { return }
        detachSession()
    }

    /// Stop, corrections and the user's own instructions always come first.
    func asksLiveView(_ text: String) -> Bool {
        guard liveViewUse.connected, connection != nil, authority?.isActive == true, isRunning, taskStarted,
              activeMode == .drive, !external, lesson == nil, lessonResume == nil, correctionPhase == .idle,
              interruptedEdit == nil, !correctionControlAvailable(text),
              WatchSubmission.classify(text, mode: activeMode)?.isStop != true else { return false }
        return HistoricalTaskQuery(text) == nil && LiveView.isQuestion(text)
    }

    func askLiveView(_ text: String) {
        guard let conn = connection else { return }
        let question = LiveAnswer(id: UUID().uuidString.lowercased(), question: text)
        taskView.liveAnswer = question
        Task { @MainActor [weak self] in
            do { try await conn.sendLiveQuestion(text, id: question.id) }
            catch {
                guard let self, self.connection === conn else { return }
                self.receiveLiveReply(LiveReply(id: question.id, text: "", status: .unavailable))
            }
        }
    }

    func receiveLiveReply(_ reply: LiveReply) {
        guard var answer = taskView.liveAnswer, !answer.finished, reply.id == nil || reply.id == answer.id else { return }
        switch reply.status {
        case nil:
            answer.text = reply.text
        case .answered where !reply.text.isEmpty, .refused where !reply.text.isEmpty:
            answer.text = reply.text
            answer.finished = true
        case .stopped, .superseded:
            taskView.liveAnswer = nil
            return
        case .idle, .ended:
            answer.text = "The task moved on before Pip could answer."
            answer.finished = true
        case .answered, .refused, .unavailable:
            answer.text = "Pip couldn’t answer that right now."
            answer.finished = true
        }
        taskView.liveAnswer = answer
    }

    /// An unfinished answer belongs to the task that was running.
    func settleLiveAnswer() {
        if taskView.liveAnswer?.finished == false { taskView.liveAnswer = nil }
    }

    /// The ordered consumer waits for a native action. Costs, words and state from the live view do not.
    func receiveDuringAction(_ event: BrainServerEvent, on conn: BrainConnection) async {
        guard connection === conn else { return }
        await handleServerEvent(event)
    }

    /// Timings only. Never the question, the answer or anything about the window.
    func noteLiveView(_ report: LiveViewReport) {
        func words(_ value: Double?) -> String { value.map { String(Int($0.rounded())) } ?? "none" }
        Self.liveViewLog.info("""
            state=\(report.state.rawValue, privacy: .public) connect_ms=\(words(report.connectMs), privacy: .public) \
            first_text_ms=\(words(report.firstTextMs), privacy: .public) reply_ms=\(words(report.replyMs), privacy: .public)
            """)
    }
}
