import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct LocalMemorySubmissionTests {
    private let now = ISO8601DateFormatter().date(from: "2026-12-27T10:00:00Z")!

    private func session(_ store: ConversationStore, defaults: UserDefaults) -> LiveSessionController {
        let live = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
        live.activeMode = .guide
        live.setHUDVisible(true)
        live.historyQueryNow = { now }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        live.historyQueryCalendar = calendar
        return live
    }

    @Test func typedAndReviewedTranscriptUseSameReadOnlyRouteAfterRestart() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let url = folder.appendingPathComponent("history.json")
        let saved = ConversationStore(fileURL: url, now: { now.addingTimeInterval(-13 * 3600) })
        let mail = saved.newConversation()
        let turn = try #require(ConversationTurn(store: saved, requestID: UUID(), goal: "Archive old PR messages",
                                                 target: "com.apple.mail", mode: .drive))
        turn.record(id: "move", kind: "move", verified: true, certainty: .observedEffect)
        turn.finish(.completed, summary: "Do not echo the reply")
        saved.newConversation()
        let note = try #require(saved.begin(goal: "Review notes", target: "com.apple.Notes", mode: "guide"))
        saved.finish(note, status: .uncertain)
        saved.close()
        let bytes = try Data(contentsOf: url)
        let store = ConversationStore(fileURL: url)
        let live = session(store, defaults: defaults)
        let question = "What did we do yesterday?"
        live.draft.editorText.wrappedValue = question
        #expect(live.draft.isTypedSubmission(question))
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("Archive old PR messages") && live.statusLine.contains("Review notes"))
        #expect(live.statusLine.contains("Unverified"))
        #expect(live.taskState == .ended(.reply(live.statusLine)))
        #expect(live.draft.text.isEmpty && live.activeEntryID == nil)

        let refinement = "Specifically in Mail?"
        live.draft.pendingTranscript = refinement
        #expect(!live.submitDraft())
        live.draft.text = refinement
        live.draft.pendingTranscript = nil
        live.draft.reviewingVoice = true
        #expect(!live.draft.isTypedSubmission(refinement))
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("Archive old PR messages") && !live.statusLine.contains("Review notes"))
        #expect(!live.statusLine.contains("Do not echo"))
        #expect(!live.draft.reviewingVoice && live.draft.text.isEmpty)
        #expect(live.currentTurn == nil && !live.isRunning && live.connection == nil)
        #expect(live.grant == nil && live.authority == nil && live.targetBundle == nil)
        #expect(try Data(contentsOf: url) == bytes)

        store.delete(mail)
        #expect(!live.statusLine.contains("Archive old PR messages") && live.taskState == .idle)
        #expect(!live.companion.statusText.contains("Archive old PR messages"))
        live.draft.load(refinement, voiceDerived: true)
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("No matching saved tasks"))
        #expect(store.conversations.flatMap(\.entries).map(\.id) == [note])
    }

    @Test func privacyAndNavigationInvalidateScopeAndNeverSaveTheQuery() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ConversationStore(inMemory: true)
        let live = session(store, defaults: defaults)
        let question = "What did we do yesterday in Mail?"
        live.draft.load(question, voiceDerived: true)
        try #require(live.submitDraft())
        #expect(live.historyQueryDay != nil && store.conversations.isEmpty)
        store.newConversation()
        #expect(live.historyQueryDay == nil)
        live.draft.editorText.wrappedValue = question
        try #require(live.submitDraft())
        store.setPrivate(true)
        #expect(live.historyQueryDay == nil && live.taskState == .idle)
        live.draft.editorText.wrappedValue = question
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("Private mode") && live.historyQueryDay == nil)
        #expect(store.conversations.isEmpty)
        store.setPrivate(false)
        live.draft.editorText.wrappedValue = "Specifically in Mail?"
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("Which day"))
        #expect(store.conversations.flatMap(\.entries).isEmpty)
    }

    @Test func admissionAndBusyGuardsPrecedeLookup() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ConversationStore(inMemory: true)
        let live = session(store, defaults: defaults)
        live.draft.editorText.wrappedValue = "What did we do yesterday in otp 123456?"
        #expect(!live.submitDraft() && live.blocker == .secretInRequest)
        let question = "What did we do yesterday in Mail?"
        live.draft.editorText.wrappedValue = "Open Mail"
        live.accessibilityAllowed = { false }
        #expect(!live.submitDraft() && live.blocker == .noAccessibility)
        live.draft.editorText.wrappedValue = question
        live.accessibilityAllowed = { true }
        live.pendingApproval = "Review"
        #expect(!live.submitDraft() && live.pendingApproval == "Review")
        live.pendingApproval = nil
        live.nativeActionPending = true
        #expect(!live.submitDraft())
        live.nativeActionPending = false
        live.isRunning = true
        #expect(!live.submitDraft())
        live.isRunning = false
        live.setHUDVisible(false)
        #expect(!live.submitDraft())
        #expect(live.historyQueryDay == nil && store.conversations.isEmpty)
        #expect(live.routeLocalMemoryQuery("Write a note", mode: .guide, typed: true) == nil)
    }

    @Test func localReplyNeedsNoDesktopButNextActionStillDoes() throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let store = ConversationStore(inMemory: true)
        let live = session(store, defaults: defaults)
        live.activeMode = .drive
        var checks = 0
        live.accessibilityAllowed = { checks += 1; return false }
        live.inputMonitoringAllowed = { checks += 1; return false }
        live.draft.editorText.wrappedValue = "What did we do yesterday?"
        try #require(live.submitDraft())
        live.draft.load("Specifically in Mail?", voiceDerived: true)
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("No matching saved tasks") && checks == 0)
        #expect(live.connection == nil && live.grant == nil && live.authority == nil)
        live.draft.editorText.wrappedValue = "Open Mail"
        #expect(!live.submitDraft() && live.blocker == .noAccessibility)
        #expect(checks == 1 && store.conversations.isEmpty)
    }
}
