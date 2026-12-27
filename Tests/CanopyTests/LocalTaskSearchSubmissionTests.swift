import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct LocalTaskSearchSubmissionTests {
    @Test func capabilityQuestionAndSearchForItsWordsStayLocal() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ConversationStore(inMemory: true)
        let question = "How does memory work?"
        let goal = "Draft FAQ: " + question
        let id = try #require(store.begin(goal: goal, mode: "guide"))
        store.finish(id, status: .completed)
        let before = store.conversations
        let live = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
        live.activeMode = .guide
        live.setHUDVisible(true)

        let storage = "locally on this Mac"
        for (query, expected, excluded) in [(question, storage, goal), ("Search my history for " + question, goal, storage)] {
            live.draft.editorText.wrappedValue = "What did we do today?"
            try #require(live.submitDraft())
            #expect(live.historyQueryDay != nil)
            #expect(live.requiresLocalMemoryReply(query))
            live.draft.editorText.wrappedValue = query
            live.pendingApproval = "Review"
            #expect(!live.submitDraft() && live.draft.text == query)
            live.pendingApproval = nil
            try #require(live.submitDraft())
            #expect(live.historyQueryDay == nil)
            #expect(live.statusLine.contains(expected) && !live.statusLine.contains(excluded))
            #expect(store.conversations == before && live.currentTurn == nil && live.connection == nil)
        }
    }

    @Test func topicSearchPrecedesWatchClarificationWithoutRecordingATurn() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ConversationStore(inMemory: true)
        let goal = "Export .mat files from June"
        let id = try #require(store.begin(goal: goal, mode: "guide"))
        store.finish(id, status: .completed)
        let before = store.conversations
        let live = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
        live.activeMode = .guide
        live.setHUDVisible(true)
        let query = "Search my history for export .mat files"
        live.draft.editorText.wrappedValue = query
        #expect(live.reviewedWatchSubmission == nil)
        live.pendingApproval = "Review"
        #expect(!live.submitDraft() && live.draft.text == query)
        live.pendingApproval = nil
        try #require(live.submitDraft())
        #expect(live.statusLine.contains(goal) && live.draft.text.isEmpty)
        #expect(store.conversations == before && live.currentTurn == nil)
        #expect(live.pipWatch.phase == .closed && live.connection == nil)
    }

    @Test func staleFileAsksForReloadAndEmptyHistoryReportsNoMatches() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let url = folder.appendingPathComponent("history.json")
        let store = ConversationStore(fileURL: url)
        let goal = "Find travel invoices"
        let id = try #require(store.begin(goal: goal, mode: "guide"))
        store.finish(id, status: .completed)
        let live = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
        live.activeMode = .guide
        live.setHUDVisible(true)
        func search() throws {
            live.draft.editorText.wrappedValue = "Search history for trip bills"
            try #require(live.submitDraft())
        }
        try search()
        #expect(live.statusLine.contains(goal))
        try FileManager.default.removeItem(at: url)
        try search()
        #expect(live.statusLine.contains("Reload History") && !live.statusLine.contains(goal))
        #expect(store.selectedMemorySnapshot == nil && store.selectedMemory.isEmpty)
        store.reload()
        try search()
        #expect(store.selectedMemorySnapshot == [] && live.statusLine.contains("no matching"))
        #expect(store.conversations.isEmpty && live.connection == nil)
    }

    @Test func topicSearchUsesOnlySelectedMemoryAndLeavesNoTurnOrStaleReply() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ConversationStore(inMemory: true)
        let other = try #require(store.begin(goal: "Find the travel invoices for May", mode: "guide"))
        store.finish(other, status: .completed)
        let selected = store.newConversation()
        let goal = "Find the travel invoices for June"
        let id = try #require(store.begin(goal: goal, mode: "guide"))
        store.recordReply("Do not display this reply", for: id)
        store.finish(id, status: .failed)
        let before = store.conversations
        let live = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
        live.activeMode = .guide
        live.setHUDVisible(true)
        live.draft.editorText.wrappedValue = "What did we do today?"
        try #require(live.submitDraft())
        #expect(live.historyQueryDay != nil)
        let search = "Search my history for trip bills"
        live.draft.editorText.wrappedValue = search
        try #require(live.submitDraft())
        #expect(live.historyQueryDay == nil)
        #expect(live.statusLine.contains(goal))
        #expect(!live.statusLine.contains("May") && !live.statusLine.contains("Do not display"))
        #expect(!live.statusLine.contains("Completed"))
        #expect(live.draft.text.isEmpty && live.currentTurn == nil && live.activeEntryID == nil)
        #expect(!live.isRunning && live.connection == nil && live.grant == nil && live.authority == nil)
        #expect(store.conversations == before)

        store.setPrivate(true)
        #expect(!live.statusLine.contains(goal))
        live.draft.editorText.wrappedValue = search
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("Private mode") && store.conversations.isEmpty)
        store.setPrivate(false)
        live.draft.load("What did we do about trip bills?", voiceDerived: true)
        try #require(live.submitDraft())
        #expect(live.statusLine.contains(goal))
        store.delete(selected)
        #expect(!live.statusLine.contains(goal) && !live.companion.statusText.contains(goal))
        live.draft.editorText.wrappedValue = "Find previous tasks about trip bills for June"
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("no matching") && !live.statusLine.contains(goal))
        #expect(store.conversations.flatMap(\.entries).map(\.id) == [other])
    }

    @Test func guardedSearchNeverStartsAnAction() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ConversationStore(inMemory: true)
        var foregroundReads = 0
        let live = LiveSessionController(defaults: defaults, foreground: {
            foregroundReads += 1
            return nil
        }, conversations: store)
        live.activeMode = .guide
        live.setHUDVisible(true)
        live.draft.editorText.wrappedValue = "Search history for otp 123456"
        #expect(!live.submitDraft() && live.blocker == .secretInRequest)
        let query = "Search history for invoices and send them"
        #expect(LiveSessionController.isLocalMemoryQuery(query))
        let target = try #require(DesktopTarget(pid: 42, bundle: "com.example.fixture", window: nil))
        let previous = foregroundReads
        #expect(!live.submitCommand(query, mode: .guide, notes: nil, requiredReviewTarget: target))
        #expect(foregroundReads == previous)
        live.draft.editorText.wrappedValue = query
        live.pendingApproval = "Review"
        #expect(!live.submitDraft() && live.pendingApproval == "Review" && live.draft.text == query)
        live.pendingApproval = nil
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("no matching"))
        #expect(!live.isRunning && live.connection == nil && live.grant == nil && store.conversations.isEmpty)
        #expect(live.routeLocalMemoryQuery("Send an invoice", mode: .guide, typed: true) == nil)
    }
}
