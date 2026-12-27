import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient
@testable import Canopy

@MainActor
struct AnswerProvenanceSessionTests {
    private let sourceQuestion = "How do you know that?"
    private let recordedAt = Date(timeIntervalSince1970: 1_761_705_600)

    @Test func historyQueryExplainsOnlyTheDisplayedDatedRecordsAndForgetsDeletedHistory() throws {
        let history = ConversationStore(inMemory: true, now: { recordedAt })
        let id = try #require(history.begin(goal: "Looked up a fixture message", target: "com.apple.mail",
                                            mode: "drive"))
        history.finish(id, status: .completed)
        let conversationID = try #require(history.selectedID)
        history.newConversation()
        let session = LiveSessionController(foreground: {
            Issue.record("A history question must not inspect the current app")
            return nil
        }, conversations: history)
        session.activeMode = .guide
        session.setHUDVisible(true)
        session.historyQueryNow = { recordedAt.addingTimeInterval(86_400) }
        session.draft.load("What did we do yesterday in Mail?")
        try #require(session.submitDraft())
        #expect(session.statusLine.contains("Looked up a fixture message"))
        session.draft.load(sourceQuestion)
        try #require(session.submitDraft())
        #expect(session.statusLine.contains("saved task record dated " +
                                          recordedAt.formatted(date: .abbreviated, time: .omitted)))
        #expect(!session.statusLine.contains("verified a result") && !session.statusLine.contains("fixture message"))
        #expect(history.conversations.flatMap(\.entries).map(\.id) == [id])
        #expect(session.connection == nil && session.grant == nil)

        history.delete(conversationID)
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine == AnswerProvenance().explanation)
    }

    @Test func noMatchAndConversationChangesCannotReuseOldSources() throws {
        let history = ConversationStore(inMemory: true, now: { recordedAt })
        let id = try #require(history.begin(goal: "Checked a fixture", target: "com.apple.mail", mode: "drive"))
        history.finish(id, status: .completed)
        let session = LiveSessionController(foreground: { nil }, conversations: history)
        session.historyQueryNow = { recordedAt.addingTimeInterval(86_400) }
        for query in ["What did we do yesterday in Mail?", "What did we do yesterday in Finder?"] {
            try #require(session.submitCommand(query, mode: .drive, notes: nil))
        }
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine == AnswerProvenance().explanation)

        try #require(session.submitCommand("What did we do yesterday in Mail?", mode: .drive, notes: nil))
        history.setPrivate(true)
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine == AnswerProvenance().explanation)
        #expect(history.conversations.isEmpty)
        history.setPrivate(false)
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine == AnswerProvenance().explanation)
    }

    @Test(arguments: [false, true])
    func verifiedPlannerResultExplainsTheAppResultAndAppNotesWhenIncluded(_ includeNotes: Bool) async throws {
        let session = LiveSessionController(foreground: { nil })
        try #require(session.beginTurn(goal: "Check the fixture", target: nil, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        if includeNotes { session.markAppNotesAttached(to: session.currentTurn, appName: "Fixture") }
        let native = DesktopResult.inspection("Synthetic evidence")
        session.currentTurn?.record(id: "check", kind: "verify", verified: native.verified,
                                    certainty: native.dispatchCertainty)
        session.recordActionProgress(id: "check", kind: "verify", verified: native.verified,
                                     certainty: native.dispatchCertainty, evidence: native.evidence, message: native.message)
        session.currentTurn?.recordVerifiedObservation(native, kind: "verify", at: recordedAt)
        await session.handleServerEvent(.plannerResult(status: "completed", summary: "The result was checked."))
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine.contains("included your saved app notes") == includeNotes)
        #expect(session.statusLine.contains("verified a result in the app"))
        #expect(!session.statusLine.contains("Synthetic evidence"))
        #expect(session.connection == nil && session.grant == nil)
    }

    @Test func falseVerificationAndUnresolvedEffectsStayUnknown() async throws {
        let session = LiveSessionController(foreground: { nil })
        try #require(session.beginTurn(goal: "Check the fixture", target: nil, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        session.currentTurn?.recordVerifiedObservation(.inspection("Window identity only"), kind: "inspect")
        session.currentTurn?.recordVerifiedObservation(.dispatched("Only sent", changed: true), kind: "verify")
        session.currentTurn?.recordVerifiedObservation(.partialPlacement("Partial"), kind: "move_window")
        #expect(session.currentTurn?.observationVerifiedAt == nil)
        await session.handleServerEvent(.instantReply("Looks good."))
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine == AnswerProvenance().explanation)

        try #require(session.beginTurn(goal: "Check another fixture", target: nil, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        session.currentTurn?.recordVerifiedObservation(.inspection("Synthetic evidence"), kind: "verify")
        session.currentTurn?.record(id: "fixture", kind: "type", verified: false, certainty: .possiblySent)
        await session.handleServerEvent(.instantReply("Looks good."))
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine == AnswerProvenance().explanation)
    }

    @Test func privateAndBypassedNotesNeverLeaveProvenance() async throws {
        let session = LiveSessionController(foreground: { nil })
        session.conversations.setPrivate(true)
        try #require(session.beginTurn(goal: "Check the fixture", target: nil, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        session.currentTurn?.recordVerifiedObservation(.inspection("Synthetic evidence"), kind: "verify")
        #expect(session.currentTurn?.observationVerifiedAt == nil)
        await session.handleServerEvent(.instantReply("Checked."))
        #expect(session.answerProvenance == AnswerProvenance())

        session.conversations.setPrivate(false)
        try #require(session.beginTurn(goal: "Check the fixture", target: nil, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        session.markAppNotesAttached(to: session.currentTurn, appName: "Fixture")
        await session.handleServerEvent(.appNotesBypassed)
        await session.handleServerEvent(.plannerResult(status: "response", summary: "A fixture reply"))
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine == AnswerProvenance().explanation)
    }

    @Test func routedOrActiveTaskCannotSendTheSourceQuestionAsALiveQuestion() throws {
        let session = LiveSessionController(foreground: { nil })
        let pid = Int32.max
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.fixture",
                                                window: AXUIElementCreateApplication(pid)))
        session.activeMode = .background
        session.appExperience.verified("click", in: target)
        try #require(session.backgroundDestinations.contains { $0.target == target })
        #expect(!session.submitCommand(sourceQuestion, mode: .background, notes: nil, routedTarget: target))
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit(startMonitor: { { true } }))
        session.authority = gate
        let placeholder = try #require(URL(string: "ws://127.0.0.1:9/v1/session"))
        session.connection = BrainConnection(url: placeholder, authority: gate)
        session.activeMode = .drive
        session.isRunning = true
        session.taskStarted = true
        session.liveViewUse.connected = true
        #expect(session.asksLiveView("What is happening?"))
        #expect(!session.asksLiveView(sourceQuestion))
        #expect(!session.submitCommand(sourceQuestion, mode: .drive, notes: nil))

        let link = PanelConnection(session: session, stopPending: false, mode: .act, openPip: {}, openHistory: {},
                                   openSettings: {}, hidePip: {}, closePanel: {})
        _ = link.perform(.correct(sourceQuestion))
        #expect(session.taskView.liveAnswer == nil && session.pendingCorrection == nil)
        #expect(session.isRunning && session.correctionPhase == .idle && gate.isActive)
    }
}
