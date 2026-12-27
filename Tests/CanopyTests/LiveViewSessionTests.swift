@testable import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

/// Who gets the words typed during a task. No socket is opened, so nothing can be sent.
@MainActor
struct LiveViewSessionTests {
    private static let model = "openai:gpt-6.1-terra"

    private func withSession(running: Bool = true, _ body: (LiveSessionController) throws -> Void) throws {
        let domain = "LiveView." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.activeMode = .drive
        if running {
            let gate = LiveExecutionAuthority(mode: .drive)
            let admitted = gate.admit(startMonitor: { { true } })
            try #require(admitted)
            session.authority = gate
            session.connection = BrainConnection(url: try #require(URL(string: "ws://127.0.0.1:9/v1/session")), authority: gate)
            session.liveViewUse = LiveViewUse(launched: true, connected: true)
            session.taskView = TaskView(request: "Export the file", state: .working)
            session.isRunning = true
            session.taskStarted = true
        }
        try body(session)
        session.emergencyStop()
    }

    @Test func aQuestionDoesNotDisturbTheTask() throws {
        try withSession { session in
            #expect(session.submitCommand("What is happening?", mode: .drive, notes: nil))
            #expect(session.taskView.liveAnswer?.question == "What is happening?" && session.taskView.liveAnswer?.text == "")
            #expect(session.isRunning && session.taskStarted && session.correctionPhase == .idle)
            #expect(session.pendingCorrection == nil && session.authority?.isActive == true)
            #expect(session.taskView.state == .working && session.taskView.request == "Export the file")
        }
    }

    @Test(arguments: ["Stop", "stop now", "ruko"]) func stopAlwaysWins(_ text: String) throws {
        try withSession { session in
            guard session.correctionControlAvailable(text) else { return #expect(!session.asksLiveView(text)) }
            #expect(session.submitCommand("What is happening?", mode: .drive, notes: nil))
            #expect(session.submitCommand(text, mode: .drive, notes: nil))
            #expect(!session.isRunning && session.connection == nil && session.taskView.liveAnswer == nil)
        }
    }

    @Test(arguments: ["Actually, make it blue", "Instead, use Friday", "no, is that the right one?", "redirect to Notes", "pause"])
    func correctionsComeBeforeQuestions(_ text: String) throws {
        try withSession { session in
            #expect(!session.asksLiveView(text))
            #expect(session.submitCommand(text, mode: .drive, notes: nil))
            #expect(session.correctionPhase == .draining && session.taskView.liveAnswer == nil)
        }
    }

    /// An app named by the user is a new instruction, never something to chat about.
    @Test(arguments: ["Open Notes and type hello", "Open Notes and type hello?", "Can you open Safari?",
                      "What is this? Open Notes and type hello"])
    func appRoutingIsNotAnswered(_ text: String) throws {
        try withSession { session in
            #expect(!session.asksLiveView(text))
            #expect(!session.submitCommand(text, mode: .drive, notes: nil))
            #expect(session.taskView.liveAnswer == nil && session.isRunning)
        }
    }

    @Test func savedHistoryStaysOutOfLiveView() throws {
        try withSession { session in
            let panel = PanelConnection(session: session, stopPending: false, mode: .act, openPip: {}, openHistory: {},
                                        openSettings: {}, hidePip: {}, closePanel: {})
            for text in ["What did we do yesterday?", "Specifically in Mail?", "What did we do last night?"] {
                #expect(!session.asksLiveView(text))
                #expect(!session.submitCommand(text, mode: .drive, notes: nil))
                session.draft.text = text
                _ = panel.perform(.correct(text))
                #expect(session.draft.text == text && session.pendingCorrection == nil)
                #expect(session.correctionPhase == .idle && session.taskView.state == .working)
                #expect(session.taskView.liveAnswer == nil && session.isRunning)
            }
        }
    }

    @Test func aChosenWindowIsNeverAQuestion() throws {
        try withSession { session in
            let target = try #require(DesktopTarget(pid: 42, bundle: "com.example.app", window: nil))
            #expect(!session.submitCommand("What is this?", mode: .background, notes: nil, routedTarget: target))
            #expect(session.taskView.liveAnswer == nil)
        }
    }

    @Test func thePanelSendsAQuestionAsTypedAndEverythingElseAsAChange() throws {
        try withSession { session in
            var link = PanelConnection(session: session, stopPending: false, mode: .act, openPip: {}, openHistory: {},
                                       openSettings: {}, hidePip: {}, closePanel: {})
            #expect(link.state.canAsk)
            session.draft.text = "What is happening?"
            _ = link.perform(.correct("What is happening?"))
            #expect(session.taskView.liveAnswer?.question == "What is happening?" && session.draft.text.isEmpty)
            #expect(session.correctionPhase == .idle)
            _ = link.perform(.correct("make it blue"))
            #expect(session.pendingCorrection == "Instead, make it blue" && session.correctionPhase == .draining)
            session.liveViewUse.connected = false
            link.mode = .act
            #expect(!link.state.canAsk)
        }
    }

    @Test func withoutALiveViewNothingChanges() throws {
        try withSession { session in
            session.liveViewUse.connected = false
            #expect(!session.asksLiveView("What is happening?"))
            #expect(!session.submitCommand("What is happening?", mode: .drive, notes: nil))
            #expect(session.taskView.liveAnswer == nil)
        }
    }

    @Test func onlyTheNewestQuestionIsAnswered() throws {
        try withSession { session in
            session.askLiveView("What is this?")
            let first = try #require(session.taskView.liveAnswer?.id)
            session.askLiveView("And that?")
            let second = try #require(session.taskView.liveAnswer?.id)
            session.receiveLiveReply(LiveReply(id: first, text: "Old", status: .answered))
            #expect(session.taskView.liveAnswer?.text == "")
            session.receiveLiveReply(LiveReply(id: second, text: "A chart", status: nil))
            #expect(session.taskView.liveAnswer?.text == "A chart" && session.taskView.liveAnswer?.finished == false)
            session.receiveLiveReply(LiveReply(id: second, text: "A chart of sales.", status: .answered))
            session.receiveLiveReply(LiveReply(id: second, text: "Late", status: nil))
            #expect(session.taskView.liveAnswer?.text == "A chart of sales." && session.taskView.liveAnswer?.finished == true)
            // An answer is display only. The task's own state and written reply are untouched.
            #expect(session.taskView.state == .working && session.isRunning)
        }
    }

    @Test func aRefusalSaysSoAndAnUnfinishedAnswerEndsWithItsTask() throws {
        try withSession { session in
            session.askLiveView("What is this?")
            session.receiveLiveReply(LiveReply(id: nil, text: "", status: .unavailable))
            #expect(session.taskView.liveAnswer?.text == "Pip couldn’t answer that right now.")
            session.askLiveView("And that?")
            session.finishTurn(.completed, summary: "Done")
            #expect(session.taskView.liveAnswer == nil)
        }
    }

    @Test func itIsOfferedOnlyForAnOpenAIModelThatMayGetPictures() throws {
        try withSession(running: false) { session in
            @MainActor func choose(_ chain: String, online: Bool = true) {
                #expect(session.preferences.update { $0.localOnly = true; $0.providerChain = chain })
                if online { #expect(session.preferences.update { $0.localOnly = false }) }
            }
            choose(Self.model)
            #expect(!session.liveViewOffered)
            #expect(session.setSharing(.pictures, company: "OpenAI", enabled: true))
            #expect(session.liveViewOffered && !session.wantsLiveView)
            #expect(session.setLiveView(true) && session.wantsLiveView)
            choose(Self.model, online: false)
            #expect(!session.wantsLiveView)
            choose("anthropic:claude-sonnet-5-6")
            #expect(!session.wantsLiveView)
            choose(Self.model)
            #expect(session.wantsLiveView)
            #expect(session.setSharing(.pictures, company: "OpenAI", enabled: false))
            #expect(!session.wantsLiveView)
        }
    }

    @Test func turningItOffStopsARunningTaskEvenWhenItCannotBeSaved() throws {
        try withSession { session in
            // A second writer makes this session's settings stale.
            #expect(Preferences(defaults: session.defaults).update { $0.liveView = true })
            #expect(!session.setLiveView(false))
            #expect(!session.isRunning && session.connection == nil && !session.liveViewChosen)
            #expect(session.statusLine.contains("live view"))
        }
    }

    @Test func anIdleConnectionThatNoLongerMatchesIsRetired() throws {
        try withSession { session in
            session.isRunning = false
            session.taskStarted = false
            session.prepareForLiveView()
            #expect(session.connection == nil && !session.liveViewUse.launched)
        }
    }
}
