import ApplicationServices
import CanopyBrainClient
import Foundation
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
        #expect(session.pipWatch.phase == .closed)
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
}
