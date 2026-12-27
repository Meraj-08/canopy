import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct ConnectedConversationTests {
    private func session(_ store: ConversationStore) -> LiveSessionController {
        let controller = LiveSessionController(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                               foreground: { nil }, conversations: store)
        controller.setHUDVisible(true)
        return controller
    }

    @Test func memoryRequiresAnEditorAuthoredGoal() throws {
        let store = ConversationStore(inMemory: true)
        let live = session(store)
        let goal = "Remember that my project is Orchard"
        live.draft.load(goal)
        try #require(live.beginTurn(goal: goal, target: nil, mode: .guide))
        live.finishTurn(.completed, summary: "Done")
        #expect(store.selectedMemory.isEmpty)

        live.draft.editorText.wrappedValue = ""
        live.draft.editorText.wrappedValue = "  " + goal
        try #require(live.beginTurn(goal: goal, target: nil, mode: .guide))
        live.finishTurn(.completed, summary: "Done")
        #expect(store.selectedMemory.compactMap(\.fact) == ["my project is Orchard"])
        #expect(store.selectedConversation?.entries.count == 2)
    }

    @Test func attachingAppNotesExcludesAnOtherwiseEligibleTypedTurn() throws {
        let store = ConversationStore(inMemory: true)
        let live = session(store)
        let goal = "Remember that my project is Orchard"
        live.draft.editorText.wrappedValue = goal
        try #require(live.beginTurn(goal: goal, target: nil, mode: .guide))
        try #require(store.selectedConversation?.entries.last?.memorySource != nil)
        live.markAppNotesAttached(to: live.currentTurn, appName: "Fixture")
        live.finishTurn(.completed, summary: "Done")
        let entry = try #require(store.selectedConversation?.entries.last)
        #expect(entry.status == .completed && entry.memorySource == nil)
        #expect(store.selectedMemory.isEmpty)
    }

    @Test func oneRequestAcrossSurfacesLocksNavigationUntilStopAndNeverReplays() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("history.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConversationStore(fileURL: url)
        let live = session(store)
        let previous = store.newConversation()
        let selected = store.newConversation()
        live.selectMode(.dryRun)
        live.draft.load("Preview my example")
        try #require(live.submitDraft())
        let id = try #require(live.activeEntryID)
        #expect(live.activeRequest == "Preview my example")
        #expect(!live.canRecord && !live.canSubmitDraft && live.draft.text.isEmpty)
        live.draft.load("Another draft")
        #expect(!live.submitDraft())
        store.newConversation()
        store.select(previous)
        store.delete(selected)
        store.setPrivate(true)
        store.clear()
        #expect(!store.isPrivate && store.selectedID == selected)
        #expect(store.selectedConversation?.entries.count == 1)
        #expect(live.activeEntryID == id && live.isRunning)
        // Stop on this same main-actor turn before any transport startup.
        live.emergencyStop(reason: "Stopped")
        #expect(live.activeRequest == nil && live.draft.text == "Another draft")
        store.close()
        let reopened = session(ConversationStore(fileURL: url))
        #expect(!reopened.isRunning && reopened.activeRequest == nil && reopened.draft.text.isEmpty)
        let entry = try #require(reopened.conversations.selectedConversation?.entries.first)
        #expect(entry.id == id && entry.status == .stopped && entry.reply == "Stopped")
    }

    @Test func confirmedNavigationClearsDraftContextAndPrivateTurnsNeverReachDisk() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("history.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConversationStore(fileURL: url)
        let live = session(store)
        let saved = store.newConversation()
        live.draft.load("Saved draft")
        live.draft.pendingTranscript = "Review me"
        #expect(!live.canSubmitDraft && !live.canRecord)
        store.setPrivate(true)
        #expect(live.draft.text.isEmpty && live.draft.notice.isEmpty && live.draft.pendingTranscript == nil)
        #expect(store.selectedID == nil && live.contextRevision == 2)
        live.selectMode(.dryRun)
        live.draft.load("Private request")
        try #require(live.submitDraft())
        let id = try #require(live.activeEntryID)
        live.emergencyStop(reason: "Disconnected", interrupted: true)
        #expect(store.selectedConversation?.entries.last?.status == .interrupted)
        live.draft.load("Private draft")
        live.draft.pendingTranscript = "Private transcript"
        store.setPrivate(false)
        #expect(store.selectedID == saved && store.reviewForReuse(entryID: id) == nil)
        #expect(live.draft.text.isEmpty && live.draft.pendingTranscript == nil)
        #expect(live.lastGoalText.isEmpty && live.activeEntryID == nil && live.statusLine == "Ready")
        let raw = try String(contentsOf: url, encoding: .utf8)
        #expect(!raw.contains("Private") && !raw.contains("Saved draft"))
        store.setPrivate(true)
        #expect(store.conversations.isEmpty && live.activeRequest == nil)
    }

    @Test func blockedAdmissionRetainsDraftButCannotShowItAsARunningRequest() throws {
        let store = ConversationStore(inMemory: true)
        let live = session(store)
        live.selectMode(.background)
        live.draft.load("Edit a document")
        #expect(!live.submitDraft() && !live.isRunning)
        #expect(live.draft.text == "Edit a document" && live.activeRequest == nil)
        let entry = try #require(store.selectedConversation?.entries.last)
        #expect(entry.status == .blocked && entry.mode == "background")
        #expect(entry.reply == live.statusLine && entry.steps.isEmpty)
        live.isRunning = true
        #expect(live.activeRequest == nil)
        live.emergencyStop()
    }

    @Test func reviewStaysBoundToActionAndUncertaintyWinsOverCompletion() throws {
        let store = ConversationStore(inMemory: true)
        let request = UUID()
        let turn = try #require(ConversationTurn(store: store, requestID: request, goal: "Edit note",
                                                 target: "com.apple.TextEdit", mode: .background))
        #expect(ConversationTurn(store: store, requestID: request, goal: "Replay", target: nil, mode: .dryRun) == nil)
        turn.pending(id: "edit", review: true)
        #expect(store.selectedConversation?.entries.first?.steps.first?.verification == .pending)
        turn.pending(id: "edit", review: false)
        turn.record(id: "edit", kind: "set_value", verified: true, certainty: .observedEffect)
        turn.receiveReply("Updated note")
        turn.finish(.completed, summary: "Done")
        turn.finish(.failed, summary: "Stale")
        let first = try #require(store.selectedConversation?.entries.first)
        #expect(first.reply == "Updated note" && first.status == .completed)
        #expect(first.steps.map(\.id) == ["edit"] && first.steps.first?.verification == .verified)
        #expect(ConversationEntry.targetName("com.apple.TextEdit") == "TextEdit")
        #expect(ConversationStep(id: "x", summary: "Verified placement", verification: .verified).displaySummary == "Placement")

        let risky = try #require(ConversationTurn(store: store, requestID: UUID(), goal: "Move window",
                                                 target: "app", mode: .background))
        risky.pending(id: "move", review: false)
        risky.record(id: "move", kind: "move_window", verified: false, certainty: .possiblySent)
        risky.finish(.completed, summary: "Done")
        let last = try #require(store.selectedConversation?.entries.last)
        #expect(last.status == .uncertain && last.reply?.contains("Check the target") == true)
        #expect(last.steps.first?.verification == .uncertain)
    }

    @Test func interruptedEditConfirmationDoesNotCompleteTheTurn() throws {
        let store = ConversationStore(inMemory: true)
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: "private",
                                                 target: "app", mode: .background, liveVoice: true))
        turn.pending(id: "edit", review: false)
        turn.record(id: "edit", kind: "type", verified: false, certainty: .possiblySent)
        turn.confirmInterruptedEdit("other")
        #expect(turn.uncertain)
        turn.confirmInterruptedEdit("edit")
        #expect(!turn.uncertain)
        turn.finish(.interrupted, summary: "Voice stopped")
        let entry = try #require(store.selectedConversation?.entries.first)
        #expect(entry.status == .interrupted)
        #expect(entry.steps.count == 1 && entry.steps.first?.verification == .verified)
        #expect(!entry.goal.contains("private"))
    }

    @Test func cancellationBeforeDispatchAndLiveVoiceDoNotStoreRawContent() throws {
        let store = ConversationStore(inMemory: true)
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: "raw audio transcript",
                                                 target: "app", mode: .background, liveVoice: true))
        turn.pending(id: "review", review: true)
        turn.receiveReply("raw assistant reply")
        turn.finish(.refused, summary: "raw summary")
        let entry = try #require(store.selectedConversation?.entries.first)
        #expect(entry.status == .refused && entry.steps.first?.verification == .refused)
        #expect(entry.steps.first?.id == "review")
        #expect(!entry.goal.contains("raw") && entry.reply?.contains("raw") == false)
    }
}
