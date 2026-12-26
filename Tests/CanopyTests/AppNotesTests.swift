import ApplicationServices
import CanopyBrainClient
import Foundation
import os
import Testing
@testable import Canopy

@MainActor
struct AppNotesTests {
    private let bundle = "example.editor"
    private let goal = "Preview a draft"
    private let note = "Use the local example convention"
    private var window: AXUIElement { AXUIElementCreateApplication(100_001) }

    private func target(bundle: String = "example.editor", pid: pid_t = 100_001) throws -> DesktopTarget {
        try #require(DesktopTarget(pid: pid, bundle: bundle, window: window))
    }

    private func populate(_ notes: AppNotes) throws {
        try notes.save(note, id: nil, bundle: bundle, name: "Editor")
        try notes.setEnabled(true)
    }

    @Test func oneBundleOptInAndExplicitSelection() throws {
        let notes = AppNotes(storage: InMemorySecretStore())
        let editor = try target()
        let other = try target(bundle: "example.other")
        try notes.save(note, id: nil, bundle: bundle, name: "Editor")
        #expect(notes.review(target: editor, goal: goal, isPrivate: false) == nil)
        try notes.setEnabled(true)
        try notes.save("Unselected example", id: nil, bundle: bundle, name: "Editor")
        #expect(throws: AppNotes.Failure.invalidApp) {
            try notes.save("Out of scope", id: nil, bundle: other.bundle, name: "Other")
        }
        #expect(notes.review(target: other, goal: goal, isPrivate: false) == nil)
        #expect(notes.review(target: nil, goal: goal, isPrivate: false) == nil)
        let appOnly = DesktopTarget(pid: editor.pid, bundle: bundle, window: nil)
        #expect(notes.review(target: appOnly, goal: goal, isPrivate: false) == nil)
        let review = try #require(notes.review(target: editor, goal: goal, isPrivate: false))
        #expect(notes.request(for: review, selected: [], target: editor, goal: goal, isPrivate: false) == nil)
        let request = try #require(notes.request(for: review, selected: [review.notes[0].id],
                                                 target: editor, goal: goal, isPrivate: false))
        #expect(request.contains(goal) && request.contains(bundle) && request.contains(note))
        #expect(!request.contains("Unselected example"))
        let selection = (review, Set([review.notes[0].id]))
        func reviewedContext(_ providers: [String]) -> AppNotes.TaskContext? {
            notes.taskContext(target: editor, currentTarget: editor, isPrivate: false,
                              revision: notes.revision, providers: providers, selection: selection,
                              allowedCompany: { _ in false })
        }
        #expect(reviewedContext(["ollama:fixture"])?.texts == [note])
        #expect(reviewedContext(["openai:fixture"]) == nil)
    }

    @Test func normalTasksRequireSeparateOptInAndKeepHindiText() throws {
        let store = InMemorySecretStore()
        let id = UUID()
        let hindi = "शीर्षक हिन्दी में रखें।"
        let legacy = """
        {"bundle":"example.editor","name":"Editor","enabled":true,"notes":[{"id":"\(id)","text":"\(hindi)"}]}
        """
        try store.setSecret(legacy, for: "app-notes-v1")
        let notes = AppNotes(storage: store)
        let editor = try target()
        func context(_ current: DesktopTarget?, privateMode: Bool = false) -> AppNotes.TaskContext? {
            notes.taskContext(target: editor, currentTarget: current, isPrivate: privateMode,
                              revision: notes.revision, providers: ["ollama:fixture"], allowedCompany: { _ in false })
        }
        #expect(notes.library?.normalTasksEnabled == false && context(editor) == nil)
        try notes.setNormalTasksEnabled(true)
        #expect(context(editor)?.texts == [hindi])
        #expect(context(editor)?.appName == "Editor")
        let otherApp = try target(bundle: "example.other")
        let otherProcess = try target(pid: 100_002)
        #expect(context(otherApp) == nil)
        #expect(context(otherProcess) == nil)
        #expect(context(nil) == nil && context(editor, privateMode: true) == nil)
        #expect(AppNotes(storage: store).library?.normalTasksEnabled == true)
    }

    @Test func normalTaskRechecksRevisionAndRevokesOnDisable() throws {
        let notes = AppNotes(storage: InMemorySecretStore())
        try populate(notes)
        let editor = try target()
        try notes.setNormalTasksEnabled(true)
        let revision = notes.revision
        func context() -> AppNotes.TaskContext? {
            notes.taskContext(target: editor, currentTarget: editor, isPrivate: false,
                              revision: revision, providers: ["ollama:fixture"], allowedCompany: { _ in false })
        }
        var stopped = false
        notes.trackTask(try #require(context()), isRunning: { true }, isCurrent: { true }, revoke: { stopped = true })
        #expect(notes.activeTaskAppName == "Editor")
        try notes.setNormalTasksEnabled(false)
        #expect(stopped && context() == nil && notes.activeTaskAppName == nil)
        try notes.setNormalTasksEnabled(true)
        #expect(context() == nil)
    }

    @Test func failedOptOutStopsUseAndCanBeSavedOnRetry() throws {
        let storage = FailingNotesStore()
        let notes = AppNotes(storage: storage)
        try populate(notes)
        try notes.setNormalTasksEnabled(true)
        storage.failNextWrite()

        #expect(throws: AppNotes.Failure.unavailable) {
            try notes.setNormalTasksEnabled(false)
        }
        #expect(notes.library?.normalTasksEnabled == false && notes.normalOptOutPendingSave)
        #expect(AppNotes(storage: storage).library?.normalTasksEnabled == true)

        try notes.setNormalTasksEnabled(false)
        #expect(!notes.normalOptOutPendingSave)
        #expect(AppNotes(storage: storage).library?.normalTasksEnabled == false)
    }

    @Test func normalTaskRevokesWhenTheAppInFrontChanges() async throws {
        let notes = AppNotes(storage: InMemorySecretStore())
        try populate(notes)
        let editor = try target()
        var current = editor
        try notes.setNormalTasksEnabled(true)
        let receivedContext = notes.taskContext(
            target: editor, currentTarget: editor, isPrivate: false, revision: notes.revision,
            providers: ["ollama:fixture"], allowedCompany: { _ in false }
        )
        let context = try #require(receivedContext)
        var stopped = false
        notes.trackTask(context, isRunning: { true }, isCurrent: { current == editor }, revoke: { stopped = true })
        current = try target(bundle: "example.other")
        let deadline = ContinuousClock.now + .seconds(2)
        while !stopped && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(stopped && notes.activeTaskAppName == nil)
    }

    @Test func notesWithSecretsAreRefusedOnSaveAndAtDispatch() throws {
        let store = InMemorySecretStore()
        let example = "PIN 4821"
        let bundle = self.bundle
        let notes = AppNotes(storage: store)
        #expect(throws: AppNotes.Failure.secret) {
            try notes.save(example, id: nil, bundle: bundle, name: "Editor")
        }
        let old = """
        {"bundle":"\(bundle)","name":"Editor","enabled":true,"normalTasksEnabled":true,
         "notes":[{"id":"\(UUID())","text":"\(example)"}]}
        """
        try store.setSecret(old, for: "app-notes-v1")
        let restored = AppNotes(storage: store)
        let editor = try target()
        #expect(restored.taskContext(target: editor, currentTarget: editor, isPrivate: false,
                                     revision: restored.revision, providers: ["ollama:fixture"],
                                     allowedCompany: { _ in false }) == nil)
    }

    @Test func onlineRecipientsNeedTheirOwnChoice() throws {
        let notes = AppNotes(storage: InMemorySecretStore())
        try populate(notes)
        try notes.setNormalTasksEnabled(true)
        let editor = try target()
        func context(_ providers: [String], allowed: Set<String>) -> AppNotes.TaskContext? {
            notes.taskContext(target: editor, currentTarget: editor, isPrivate: false,
                              revision: notes.revision, providers: providers, allowedCompany: allowed.contains)
        }
        #expect(context(["openai:fixture"], allowed: []) == nil)
        #expect(context(["openai:fixture"], allowed: ["anthropic:fixture"]) == nil)
        #expect(context(["openai:fixture", "anthropic:fixture"], allowed: ["openai:fixture"]) == nil)
        #expect(context(["openai:fixture", "ollama:fixture"], allowed: ["openai:fixture"])?.company == "openai")
    }

    @Test func editsRemovalAndClearPersistAndInvalidateReviews() throws {
        let store = InMemorySecretStore()
        let notes = AppNotes(storage: store)
        let editor = try target()
        try populate(notes)
        try notes.save("Second", id: nil, bundle: bundle, name: "Editor")
        let review = try #require(notes.review(target: editor, goal: goal, isPrivate: false))
        let id = review.notes[0].id
        try notes.save("Edited", id: id, bundle: bundle, name: "Editor")
        #expect(AppNotes(storage: store).library?.notes.map(\.text) == ["Edited", "Second"])
        #expect(notes.request(for: review, selected: [id], target: editor, goal: goal, isPrivate: false) == nil)
        try notes.remove(id)
        #expect(AppNotes(storage: store).library?.notes.map(\.text) == ["Second"])
        try notes.clear()
        #expect(AppNotes(storage: store).library == nil)
        #expect(store.configuredAccounts(["app-notes-v1"]).isEmpty)
        try notes.save("Another app", id: nil, bundle: "example.other", name: "Other")
        #expect(notes.library?.enabled == false)
        try notes.remove(try #require(notes.library?.notes.first?.id))
        #expect(AppNotes(storage: store).library == nil)
    }

    @Test func privateModeAndStaleTargetRejectBeforeStarting() throws {
        var current = try target()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let session = LiveSessionController(defaults: defaults, foreground: { current })
        try populate(session.appNotes)
        session.draft.load(goal)
        let review = try #require(session.reviewAppNotes())
        let sameAppNewWindow = AXUIElementCreateSystemWide()
        current = try #require(DesktopTarget(pid: current.pid, bundle: bundle, window: sameAppNewWindow))
        #expect(!session.submitDraftWithAppNotes(review, selected: [review.notes[0].id]))
        #expect(!session.isRunning && session.draft.text == goal)
        current = try target(pid: 100_002)
        #expect(!session.submitDraftWithAppNotes(review, selected: [review.notes[0].id]))
        current = try target()
        session.conversations.setPrivate(true)
        session.draft.load(goal)
        #expect(session.reviewAppNotes() == nil)
        #expect(!session.submitDraftWithAppNotes(review, selected: [review.notes[0].id]))
        #expect(session.conversations.selectedConversation?.entries.isEmpty != false)
    }

    @Test func staleAppNotesReviewCannotSendWatchOrStopToBrain() throws {
        let editor = try target()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let session = LiveSessionController(defaults: defaults, foreground: { editor })
        try populate(session.appNotes)
        session.draft.load(goal)
        let review = try #require(session.reviewAppNotes())
        let selected = Set([review.notes[0].id])

        session.draft.load("Watch this build.")
        #expect(session.reviewAppNotes() == nil)
        #expect(session.submitDraftWithAppNotes(review, selected: selected))
        // Only the picker opens. Nothing is watched until the user starts it there.
        #expect(session.pipWatch.phase == .choosing(bundle))
        #expect(session.connectionState == .disconnected)
        #expect(session.conversations.selectedConversation?.entries.last?.reply?.contains(note) == false)

        session.draft.load("Stop")
        #expect(session.reviewAppNotes() == nil)
        #expect(session.submitDraftWithAppNotes(review, selected: selected))
        #expect(session.connectionState == .stopped)
        #expect(!session.isRunning)
    }

    @Test func offlineSubmissionDoesNotStartBrainOrPersistNotes() async throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(false, forKey: "canopy.autoStartBrain")
        let editor = try target()
        let manager = BrainProcessManager()
        let session = LiveSessionController(defaults: defaults, foreground: { editor }, processManager: manager)
        try populate(session.appNotes)
        session.draft.load(goal)
        let review = try #require(session.reviewAppNotes())
        try #require(session.submitDraftWithAppNotes(review, selected: [review.notes[0].id]))
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(15)
        while session.isRunning && clock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(!session.isRunning && session.connectionState == .disconnected)
        #expect(await manager.ownerToken == nil)
        let entry = try #require(session.conversations.selectedConversation?.entries.last)
        #expect(entry.goal == goal && entry.status == .failed)
        #expect(entry.reply == "Preview with app notes · Failed")
        #expect(session.lastGoalText.isEmpty)
        #expect(session.appNotes.library?.notes.first?.text == note)
    }

    @Test func panelLayoutsShareReviewStateAndAppChangesClearIt() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let hud = try String(contentsOf: root.appending(path: "Sources/Canopy/CanopyHUD.swift"), encoding: .utf8)
        let panel = try String(contentsOf: root.appending(path: "Sources/Canopy/AppNotesReviewView.swift"), encoding: .utf8)
        #expect(hud.contains("@StateObject private var appNotesEditor = AppNotesReviewEditor()"))
        #expect(hud.contains("draft: draft, editor: appNotesEditor)"))
        #expect(panel.contains("@ObservedObject var editor: AppNotesReviewEditor"))
        #expect(!panel.contains(".onAppear") && !panel.contains("@StateObject"))

        let notes = AppNotes(storage: InMemorySecretStore())
        try populate(notes)
        let editor = AppNotesReviewEditor()
        editor.updateActiveBundle(bundle)
        let review = try #require(notes.review(target: target(), goal: goal, isPrivate: false))
        editor.review = review
        editor.selected.insert(review.notes[0].id)
        editor.updateActiveBundle(bundle)
        #expect(editor.review?.target == review.target && editor.selected == [review.notes[0].id])
        editor.updateActiveBundle("example.other")
        #expect(editor.review == nil && editor.selected.isEmpty)
    }

    @Test func noteEchoIsExcludedFromSavedHistoryAndReuse() throws {
        let store = ConversationStore(inMemory: true)
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: goal, target: bundle,
                                                  mode: .dryRun, transientReply: true))
        turn.receiveReply(note)
        turn.finish(.completed, summary: note)
        let entry = try #require(store.selectedConversation?.entries.last)
        #expect(entry.reply == "Preview with app notes · Completed")
        #expect(store.reviewForReuse(entryID: entry.id, includeReply: true)?.contains(note) == false)
    }

    @Test func normalNoteEchoStaysInTheOpenTaskAndOutOfHistoryAndHandoff() async throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        let directory = FileManager.default.temporaryDirectory.appending(path: domain)
        let history = directory.appending(path: "history.json")
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = ConversationStore(fileURL: history)
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
        let editor = try target()
        try #require(session.beginTurn(goal: goal, target: editor, mode: .drive))
        session.beginHandoffProgress(goal: goal, mode: .drive)
        session.activeMode = .drive
        session.isRunning = true
        session.markAppNotesAttached(to: session.currentTurn, appName: "Editor")
        session.currentTurn?.record(id: "step", kind: "ax_press", verified: true, certainty: .observedEffect)
        session.recordActionProgress(id: "step", kind: "ax_press", verified: true,
                                     certainty: .observedEffect, evidence: note, message: note)
        await session.handleServerEvent(.assistantText(note))
        #expect(session.statusLine == note)
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: note))
        #expect(session.taskState == .ended(.checked(note)))

        let file = try String(contentsOf: history, encoding: .utf8)
        #expect(!file.contains(note))
        let handoff = try #require(session.buildHandoffPackage(draftGoal: "", mcpAttached: false, mcpStatus: nil))
        #expect(handoff.goal == goal)
        #expect(handoff.progressSummary.isEmpty && handoff.verifiedActions.isEmpty && handoff.unresolvedActions.isEmpty)
        #expect(session.handoffSummary.isEmpty && session.verifiedActions.isEmpty && session.unresolvedActions.isEmpty)

        store.close()
        let reopened = ConversationStore(fileURL: history)
        let entry = try #require(reopened.selectedConversation?.entries.last)
        #expect(entry.goal == goal && entry.status == .completed)
        #expect(entry.reply == "Used your notes for Editor. The reply was not saved.")
        #expect(entry.steps.contains { $0.id == "step" && $0.verification == .verified })
    }

    @Test func notesPreviewWithholdsResultWithoutAValidObservation() async throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let editor = try target()
        let store = ConversationStore(inMemory: true)
        let session = LiveSessionController(defaults: defaults, foreground: { editor }, conversations: store)
        try #require(session.beginTurn(goal: goal, target: editor, mode: .dryRun))
        session.activeMode = .dryRun
        session.isRunning = true
        session.taskStarted = true
        session.boundTarget = editor
        session.markAppNotesAttached(to: session.currentTurn, appName: "Editor")

        await session.handleServerEvent(.taskUpdated(status: "preview", summary: note))

        #expect(session.statusLine == AppNotes.windowChanged)
        #expect(!session.isRunning)
        #expect(store.selectedConversation?.entries.last?.status == .interrupted)
    }

    @Test func instantBypassRestoresOrdinaryHistoryAndHandoffCapture() async throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ConversationStore(inMemory: true)
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
        let editor = try target()
        let goal = "select all"
        let reply = "Selected all text"
        try #require(session.beginTurn(goal: goal, target: editor, mode: .drive))
        session.beginHandoffProgress(goal: goal, mode: .drive)
        session.activeMode = .drive
        session.isRunning = true
        session.taskStarted = true
        session.markAppNotesAttached(to: session.currentTurn, appName: "Editor")
        await session.handleServerEvent(.appNotesBypassed)
        #expect(session.currentTurn?.usedAppNotes == false)
        #expect(session.appNotes.taskNotice == "Your notes were not used for this task.")
        session.recordActionProgress(id: "selection", kind: "press", verified: true,
                                     certainty: .observedEffect, evidence: reply, message: reply)
        await session.handleServerEvent(.assistantText(reply))
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: reply))
        #expect(store.selectedConversation?.entries.last?.reply == reply)
        let handoff = try #require(session.buildHandoffPackage(draftGoal: "", mcpAttached: false, mcpStatus: nil))
        #expect(handoff.verifiedActions.count == 1)
    }

    @Test func takeoverOfNotesTaskDoesNotOfferResume() async throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let editor = try target()
        try #require(session.beginTurn(goal: goal, target: editor, mode: .drive))
        session.beginHandoffProgress(goal: goal, mode: .drive)
        session.activeMode = .drive
        session.isRunning = true
        session.taskStarted = true
        session.markAppNotesAttached(to: session.currentTurn, appName: "Editor")
        let resumeID = UUID()
        await session.handleServerEvent(.taskProgress(resumeID, []))
        #expect(session.progressID == nil)
        session.emergencyStop(takeover: true)
        #expect(session.pausedTask == nil)
        let restart = "This task used your app notes, so it can’t be resumed. Start it again."
        #expect(session.statusLine == restart)
        #expect(session.taskState == .ended(.notPossible(restart)))
    }

    @Test(arguments: [true, false]) func omittedNotesSetATaskNoticeWithoutAttaching(_ hasWindow: Bool) async throws {
        let notes = AppNotes(storage: InMemorySecretStore())
        try populate(notes)
        try notes.setNormalTasksEnabled(true)
        let editor = DesktopTarget(pid: 100_001, bundle: bundle, window: hasWindow ? window : nil)
        var attached = false
        do {
            try await notes.sendTask(goal, on: BrainConnection(), target: editor, revision: notes.revision,
                                     providers: ["openai:fixture"], selection: nil, onlineAllowed: { _ in false },
                                     isRunning: { true }, currentTarget: { hasWindow ? editor : nil }, isPrivate: { false },
                                     willAttach: { _ in attached = true }, revoke: {})
            Issue.record("An offline connection accepted the goal.")
        } catch {
            #expect(error is BrainProtocolError)
            #expect(!attached)
            #expect(notes.taskNotice == "Your notes were not used for this task.")
        }
    }
}

private final class FailingNotesStore: SecretStoring, Sendable {
    private let storage = InMemorySecretStore()
    private let failWrite = OSAllocatedUnfairLock(initialState: false)

    func failNextWrite() {
        failWrite.withLock { $0 = true }
    }

    func setSecret(_ value: String, for account: String) throws {
        let shouldFail = failWrite.withLock { flag in
            let value = flag
            flag = false
            return value
        }
        if shouldFail { throw KeychainError.invalidData }
        try storage.setSecret(value, for: account)
    }

    func getSecret(for account: String) throws -> String? {
        try storage.getSecret(for: account)
    }

    func deleteSecret(for account: String) throws {
        try storage.deleteSecret(for: account)
    }

    func configuredAccounts(_ accounts: [String]) -> [String] {
        storage.configuredAccounts(accounts)
    }
}
