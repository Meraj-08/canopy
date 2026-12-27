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
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let evening = try #require(calendar.date(bySettingHour: 19, minute: 0, second: 0, of: recordedAt))
        let history = ConversationStore(inMemory: true, now: { evening })
        let id = try #require(history.begin(goal: "Looked up a fixture message", target: "com.apple.mail",
                                            mode: "drive"))
        history.finish(id, status: .completed)
        let conversationID = try #require(history.selectedID)
        history.newConversation()
        let other = try #require(history.begin(goal: "Sorted fixture files", target: "com.apple.finder", mode: "guide"))
        history.finish(other, status: .completed)
        let session = LiveSessionController(foreground: {
            Issue.record("A history question must not inspect the current app")
            return nil
        }, conversations: history)
        session.activeMode = .drive
        session.accessibilityAllowed = { false }
        session.inputMonitoringAllowed = { false }
        session.setHUDVisible(true)
        session.historyQueryCalendar = calendar
        session.historyQueryNow = { evening.addingTimeInterval(86_400) }
        session.draft.load("What did we do last night?")
        try #require(session.submitDraft())
        #expect(session.answerProvenance.records.count == 2)
        session.draft.load("Specifically what did we do in Mail?")
        try #require(session.submitDraft())
        #expect(session.statusLine.contains("Looked up a fixture message"))
        #expect(!session.statusLine.contains("Sorted fixture files"))
        session.draft.load(sourceQuestion)
        try #require(session.submitDraft())
        #expect(session.statusLine.contains("saved task record dated " +
                                          evening.formatted(date: .abbreviated, time: .omitted)))
        #expect(session.answerProvenance.records == [.init(conversationID: conversationID, entryID: id, date: evening)])
        #expect(!session.statusLine.contains("verified a result") && !session.statusLine.contains("fixture message"))
        #expect(Set(history.conversations.flatMap(\.entries).map(\.id)) == [id, other])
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

    @Test func capabilityReplyDoesNotInheritHistorySources() throws {
        let history = ConversationStore(inMemory: true, now: { recordedAt })
        let id = try #require(history.begin(goal: "Checked a fixture", target: "com.apple.mail", mode: "drive"))
        history.finish(id, status: .completed)
        let conversationID = try #require(history.selectedID)
        let session = LiveSessionController(foreground: {
            Issue.record("A local reply must not inspect the current app")
            return nil
        }, conversations: history)
        session.activeMode = .drive
        session.accessibilityAllowed = { false }
        session.inputMonitoringAllowed = { false }
        session.setHUDVisible(true)
        session.historyQueryNow = { recordedAt.addingTimeInterval(86_400) }

        session.draft.load("What did we do yesterday in Mail?")
        try #require(session.submitDraft())
        #expect(session.answerProvenance.records.map(\.entryID) == [id])
        session.continuity = (ContinuityScope(.search, conversation: conversationID, entry: id,
                                              observation: session.observationGeneration), nil)

        session.draft.load("Where are my memories saved?")
        session.pendingApproval = "Fixture review"
        #expect(!session.submitDraft())
        #expect(session.answerProvenance.records.map(\.entryID) == [id])
        session.pendingApproval = nil
        try #require(session.submitDraft())
        #expect(session.statusLine.contains("locally on this Mac"))
        #expect(!session.statusLine.contains("Checked a fixture"))
        #expect(session.historyQueryDay == nil && session.answerProvenance.records.isEmpty)
        #expect(session.continuity == nil)

        session.draft.load(sourceQuestion)
        try #require(session.submitDraft())
        #expect(session.statusLine == AnswerProvenance().explanation)
        #expect(session.connection == nil && session.grant == nil)
        #expect(history.selectedConversation?.entries.map(\.id) == [id])
    }

    @Test func topicSearchCitesOnlyDisplayedRequestsAndClearsSourcesOnNoMatch() throws {
        let history = ConversationStore(inMemory: true, now: { recordedAt })
        let other = try #require(history.begin(goal: "Find February travel invoices", mode: "guide"))
        history.finish(other, status: .completed)
        let selected = history.newConversation()
        let shown = try #require(history.begin(goal: "Find March travel invoices", mode: "guide"))
        history.finish(shown, status: .failed)
        let before = history.conversations
        let session = LiveSessionController(foreground: {
            Issue.record("A source question must not inspect the current app")
            return nil
        }, conversations: history)
        session.activeMode = .guide
        session.setHUDVisible(true)

        session.draft.load("Search my history for trip bills")
        try #require(session.submitDraft())
        #expect(session.statusLine.contains("March") && !session.statusLine.contains("February"))
        session.draft.load(sourceQuestion)
        try #require(session.submitDraft())
        #expect(session.answerProvenance.records == [.init(conversationID: selected, entryID: shown, date: recordedAt)])
        #expect(session.statusLine.contains("saved task record dated"))
        #expect(!session.statusLine.contains("verified a result"))

        session.draft.load("Search my history for laptop repairs")
        try #require(session.submitDraft())
        #expect(session.statusLine.contains("no matching saved requests"))
        session.draft.load(sourceQuestion)
        try #require(session.submitDraft())
        #expect(session.statusLine == AnswerProvenance().explanation)
        #expect(session.connection == nil && session.grant == nil && history.conversations == before)
    }

    @Test(arguments: [false, true])
    func verifiedPlannerResultExplainsTheAppResultAndAppNotesWhenIncluded(_ includeNotes: Bool) async throws {
        let session = LiveSessionController(foreground: { nil })
        session.activeMode = .drive
        try #require(session.beginTurn(goal: "Check the fixture", target: nil, mode: .drive))
        session.beginHandoffProgress(goal: "Check the fixture", mode: .drive)
        session.isRunning = true
        session.taskStarted = true
        if includeNotes { session.markAppNotesAttached(to: session.currentTurn, appName: "Fixture") }
        let native = DesktopResult.inspection("Synthetic evidence")
        session.currentTurn?.record(id: "check", kind: "verify", verified: native.verified,
                                    certainty: native.dispatchCertainty)
        session.recordActionProgress(id: "check", kind: "verify", verified: native.verified,
                                     certainty: native.dispatchCertainty, evidence: native.evidence, message: native.message)
        session.recordDeliveredAnswerObservation(native, for: try fixtureAction("verify"), at: recordedAt)
        await session.handleServerEvent(.plannerResult(status: "completed", summary: "The result was checked."))
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine.contains("included your saved app notes") == includeNotes)
        #expect(session.statusLine.contains("verified a result in the app"))
        #expect(!session.statusLine.contains("Synthetic evidence"))
        #expect(session.connection == nil && session.grant == nil)
    }

    @Test func verifiedBackgroundResultExplainsTheAppResult() async throws {
        let session = LiveSessionController(foreground: { nil })
        session.activeMode = .background
        try #require(session.beginTurn(goal: "Maximize the fixture", target: nil, mode: .background))
        session.beginHandoffProgress(goal: "Maximize the fixture", mode: .background)
        session.isRunning = true
        session.taskStarted = true
        session.recordDeliveredAnswerObservation(.success("Synthetic frame change"),
                                                 for: try fixtureAction("maximize"), at: recordedAt)
        await session.handleServerEvent(.instantReply("Maximized the fixture."))
        session.draft.load("What’s your source?")
        try #require(session.submitDraft())
        #expect(session.statusLine.contains("verified a result in the app"))
        #expect(!session.statusLine.contains("Synthetic frame change"))
        #expect(session.connection == nil && session.grant == nil)
    }

    @Test func replacingSelectionOnReloadClearsNativeAndAppNoteSourcesWithoutDiscardingDraft() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("history.json")
        let history = ConversationStore(fileURL: url, now: { recordedAt })
        defer { history.close() }
        let session = LiveSessionController(foreground: { nil }, conversations: history)
        session.activeMode = .drive
        let goal = "Verify the fixture"
        try #require(session.beginTurn(goal: goal, target: nil, mode: .drive))
        session.beginHandoffProgress(goal: goal, mode: .drive)
        session.isRunning = true
        session.taskStarted = true
        session.markAppNotesAttached(to: session.currentTurn, appName: "Fixture")
        let action = try fixtureAction("verify")
        let receipt = DesktopResult.inspection("Synthetic readback")
        session.currentTurn?.record(id: action.id, kind: action.kind, result: receipt)
        session.recordDeliveredAnswerObservation(receipt, for: action, at: recordedAt)
        await session.handleServerEvent(.plannerResult(status: "completed", summary: "Checked the fixture."))
        try #require(session.answerProvenance.verifiedAt == recordedAt)
        try #require(session.answerProvenance.appNotes != nil)
        #expect(session.localMemoryDisplay == nil)

        let replacementURL = folder.appendingPathComponent("replacement/history.json")
        let replacement = ConversationStore(fileURL: replacementURL)
        let replacementID = replacement.newConversation()
        replacement.close()
        try ConversationHistoryFile(url: url).write(Data(contentsOf: replacementURL))
        session.draft.load("Unsent fixture draft")
        history.reload()

        #expect(history.selectedID == replacementID)
        #expect(session.draft.text == "Unsent fixture draft")
        #expect(session.answerProvenance == AnswerProvenance())
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine == AnswerProvenance().explanation)
    }

    @Test(arguments: [("move_window", nil as String?), ("maximize", nil), ("mail", "read"), ("mail", "search")])
    func verifiedReadbackWithoutInputExplainsTheAppResult(_ kind: String, _ operation: String?) async throws {
        let session = LiveSessionController(foreground: { nil })
        session.activeMode = .drive
        let goal = "Check the fixture"
        try #require(session.beginTurn(goal: goal, target: nil, mode: .drive))
        session.beginHandoffProgress(goal: goal, mode: .drive)
        session.isRunning = true
        session.taskStarted = true

        let action = try fixtureAction(kind, position: kind == "move_window" ? "left" : nil, operation: operation)
        let receipt = DesktopResult.inspection(operation.map { "Mail \($0) matched 1" } ?? "AX placement already matched")
        session.currentTurn?.record(id: action.id, kind: kind, result: receipt)
        session.recordExecutedAction(action, result: receipt)
        session.recordDeliveredAnswerObservation(receipt, for: action, at: recordedAt)
        await session.handleServerEvent(.plannerResult(status: "completed", summary: "The result was checked."))
        #expect(session.answerProvenance.verifiedAt == recordedAt)

        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine.contains("verified a result in the app"))
        #expect(!session.statusLine.contains(receipt.evidence))
        #expect(session.connection == nil && session.grant == nil)
    }

    @Test(arguments: [false, true])
    func localUndoExplainsOnlyAVerifiedRestoration(_ verified: Bool) async throws {
        let session = LiveSessionController(foreground: { nil })
        session.activeMode = .background
        try #require(session.beginTurn(goal: "Undo window placement", target: nil, mode: .background))
        session.beginHandoffProgress(goal: "", mode: .background)
        session.isRunning = true
        session.taskStarted = true

        let unrelatedMove = try fixtureAction("move_window", position: "left")
        session.recordDeliveredAnswerObservation(.success("Synthetic placement"), for: unrelatedMove, at: recordedAt)
        #expect(session.currentTurn?.observationVerifiedAt == nil)

        let undo = try fixtureAction("move_window", position: "undo")
        let receipt: DesktopResult = verified ? .success("Synthetic restoration") : .dispatched("Sent", changed: true)
        session.recordDeliveredAnswerObservation(receipt, for: undo, at: recordedAt)
        #expect(session.currentTurn?.observationVerifiedAt == (verified ? recordedAt : nil))
        await session.handleServerEvent(.taskUpdated(status: verified ? "verified" : "dispatched",
                                                    summary: verified ? "Original window placement restored" : "Sent"))
        try #require(session.submitCommand(sourceQuestion, mode: .background, notes: nil))
        #expect(session.statusLine.contains("verified a result in the app") == verified)
        #expect(!session.statusLine.contains("Synthetic restoration"))
        #expect(session.lastGoalText.isEmpty && session.connection == nil && session.grant == nil)
    }

    private func fixtureAction(_ kind: String, position: String? = nil, operation: String? = nil) throws -> DesktopAction {
        var args = [String: String]()
        args["position"] = position
        args["operation"] = operation
        let wire: [String: Any] = ["cmd_id": "fixture", "kind": kind, "args": args]
        let data = try JSONSerialization.data(withJSONObject: wire)
        return try JSONDecoder().decode(DesktopAction.self, from: data)
    }

    @Test func falseVerificationAndUnresolvedEffectsStayUnknown() async throws {
        let session = LiveSessionController(foreground: { nil })
        session.activeMode = .drive
        try #require(session.beginTurn(goal: "Check the fixture", target: nil, mode: .drive))
        session.beginHandoffProgress(goal: "Check the fixture", mode: .drive)
        session.isRunning = true
        session.taskStarted = true
        let inspect = try fixtureAction("inspect", operation: "read")
        let verify = try fixtureAction("verify")
        let move = try fixtureAction("move_window", position: "left")
        let undo = try fixtureAction("move_window", position: "undo")
        let mailArchive = try fixtureAction("mail", operation: "archive")
        let mailSearch = try fixtureAction("mail", operation: "search")
        let inspection = DesktopResult.inspection("Synthetic readback")
        for action in [inspect, undo, mailArchive] {
            session.recordDeliveredAnswerObservation(inspection, for: action)
            #expect(session.currentTurn?.observationVerifiedAt == nil)
        }
        session.recordDeliveredAnswerObservation(.dispatched("Only sent", changed: true), for: verify)
        session.recordDeliveredAnswerObservation(.partialPlacement("Partial"), for: move)
        session.recordDeliveredAnswerObservation(.refused("Review declined"), for: mailSearch)
        #expect(session.currentTurn?.observationVerifiedAt == nil)
        await session.handleServerEvent(.instantReply("Looks good."))
        try #require(session.submitCommand(sourceQuestion, mode: .drive, notes: nil))
        #expect(session.statusLine == AnswerProvenance().explanation)

        try #require(session.beginTurn(goal: "Check another fixture", target: nil, mode: .drive))
        session.beginHandoffProgress(goal: "Check another fixture", mode: .drive)
        session.isRunning = true
        session.taskStarted = true
        session.recordDeliveredAnswerObservation(inspection, for: verify)
        #expect(session.currentTurn?.observationVerifiedAt != nil)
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
        session.currentTurn?.recordVerifiedObservation(.inspection("Synthetic evidence"), for: try fixtureAction("verify"))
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
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        session.authority = gate
        let placeholder = try #require(URL(string: "ws://127.0.0.1:9/v1/session"))
        session.connection = BrainConnection(url: placeholder, authority: gate)
        session.activeMode = .drive
        session.isRunning = true
        session.taskStarted = true
        let link = PanelConnection(session: session, stopPending: false, mode: .act, openPip: {}, openHistory: {},
                                   openSettings: {}, hidePip: {}, closePanel: {})
        for liveConnected in [false, true] {
            session.liveViewUse.connected = liveConnected
            #expect(session.asksLiveView("What is happening?") == liveConnected)
            for question in [sourceQuestion, "What’s your source?", "How do you  know that?", "How do you\tknow that?"] {
                #expect(!session.asksLiveView(question))
                #expect(!session.submitCommand(question, mode: .drive, notes: nil))
                _ = link.perform(.correct(question))
                #expect(session.taskView.liveAnswer == nil && session.pendingCorrection == nil)
            }
        }
        #expect(session.isRunning && session.correctionPhase == .idle && gate.isActive)
    }
}
