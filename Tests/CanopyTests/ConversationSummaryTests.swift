import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct ConversationSummaryTests {
    @Test func compactsOlderTurnsAndKeepsCitedProgressAfterReopen() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let store = ConversationStore(fileURL: url)
        let presentation = ConversationSummaryPresentation()
        let chat = store.newConversation()
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: "Prepare the outline",
                                                target: nil, mode: .drive, typed: true))
        turn.pending(id: "one", review: true)
        turn.recordReview(id: "one", decision: .approved)
        turn.record(id: "one", kind: "edit", verified: true, certainty: .observedEffect)
        turn.pending(id: "two", review: true)
        turn.recordReview(id: "two", decision: .notApproved)
        turn.record(id: "two", kind: "edit", verified: false, certainty: .notSent)
        turn.record(id: "three", kind: "click", verified: false, certainty: .possiblySent)
        turn.receiveReply("Reply payload https://example.invalid/do-not-open")
        turn.finish(.completed, summary: "Raw desktop observation")
        let fact = try append("Remember that navy is the accent", to: store)
        let replyOnly = try append("Explain the outline", to: store, reply: "Unverified model claim")
        let expired = try #require(ConversationTurn(store: store, requestID: UUID(), goal: "Review the layout",
                                                   target: nil, mode: .drive, typed: true))
        expired.pending(id: "late", review: true)
        expired.recordReview(id: "late", decision: .expired)
        expired.record(id: "late", kind: "edit", verified: false, certainty: .notSent)
        expired.finish(.refused, summary: "Review expired")
        let unconfirmed = try #require(ConversationTurn(store: store, requestID: UUID(), goal: "Place the window",
                                                       target: nil, mode: .drive, typed: true))
        unconfirmed.finish(.completed, summary: "Done", unresolved: true)
        try fill(store, count: 7)
        #expect(presentation.current(for: store) == nil)
        try fill(store, count: 1)
        #expect(presentation.current(for: store)?.compactedCount == 5)
        store.close()

        let reopened = ConversationStore(fileURL: url)
        let savedHistory = try Data(contentsOf: url)
        let summary = try #require(presentation.current(for: reopened))
        #expect(try Data(contentsOf: url) == savedHistory)
        #expect(summary.conversationID == chat)
        #expect(summary.compactedCount == 5)
        let verified = try #require(items(.verified, in: summary).first { $0.id == turn.entryID })
        #expect(verified.turn == 1)
        #expect(verified.detail == "1 verified step · Text edit")
        #expect(items(.verified, in: summary).allSatisfy { $0.id != replyOnly })
        #expect(items(.requests, in: summary).first { $0.id == replyOnly }?.detail == "Reply")
        let unresolved = try #require(items(.unresolved, in: summary).first { $0.id == turn.entryID })
        #expect(unresolved.detail == "Uncertain · 1 unconfirmed · Click")
        #expect(items(.unresolved, in: summary).first { $0.id == unconfirmed.entryID }?.detail == "Outcome unconfirmed")
        let choices = items(.choices, in: summary)
        #expect(choices.first?.detail == "Review approved · Review not approved")
        #expect(choices.last?.id == fact)
        #expect(choices.last?.detail == "navy is the accent")
        #expect(choices.allSatisfy { $0.id != expired.entryID })
        let entries = try #require(reopened.selectedConversation?.entries)
        for item in summary.sections.flatMap(\.items) {
            #expect(entries[item.turn - 1].id == item.id)
        }
        #expect(!renderedText(summary).contains("Unverified model claim"))
        #expect(!renderedText(summary).contains("example.invalid"))
        #expect(!renderedText(summary).contains("Raw desktop observation"))
    }

    @Test func keepsEachCategoryBoundedAndExcludesIneligibleText() throws {
        let store = ConversationStore(inMemory: true)
        let secret = try append("verification code: 123456", to: store)
        let excluded = try #require(store.begin(goal: "Private fixture excerpt", mode: "guide", excludeFromMemory: true))
        store.finish(excluded, status: .completed)
        let long = String(repeating: "अ", count: 140)
        let longID = try append(long, to: store)
        let verified = try #require(store.begin(goal: "Check the outline", mode: "guide"))
        store.recordReply("https://example.invalid/secret", for: verified)
        store.recordStep(.init(id: "inspect", summary: "RAW AX OUTPUT", verification: .verified), for: verified)
        store.finish(verified, status: .completed, receiptID: "untrusted receipt value")
        for _ in 0..<12 { _ = try append("Remember that headings use navy", to: store) }
        try fill(store, count: ConversationSummary.recentTurnLimit)

        let summary = try #require(ConversationSummary.read(from: store))
        let choiceSection = try #require(summary.sections.first { $0.id == .choices })
        #expect(choiceSection.count == 12)
        #expect(choiceSection.items.count == ConversationSummary.sectionItemLimit)
        let rows = summary.sections.flatMap(\.items)
        #expect(rows.allSatisfy { $0.id != secret && $0.id != excluded })
        #expect(rows.allSatisfy { ($0.goal?.utf8.count ?? 0) <= ConversationSummary.textByteLimit })
        #expect(rows.allSatisfy { $0.detail.utf8.count <= ConversationSummary.textByteLimit })
        let truncated = try #require(rows.first { $0.id == longID }?.goal)
        #expect(truncated.hasSuffix("…"))
        #expect(!truncated.contains("�"))
        #expect(rows.first { $0.id == longID }?.detail == "No steps recorded")
        for omitted in ["123456", "Private fixture excerpt", "RAW AX OUTPUT", "example.invalid", "untrusted receipt value"] {
            #expect(!renderedText(summary).contains(omitted))
        }
    }

    @Test func rebuildsAfterCorrectionForgettingDeletionAndPrivateMode() throws {
        let store = ConversationStore(inMemory: true)
        let presentation = ConversationSummaryPresentation()
        let chat = store.newConversation()
        let id = try append("Remember that navy is the accent", to: store)
        try fill(store, count: 14)
        let beforeCorrection = try #require(presentation.current(for: store))
        #expect(renderedText(beforeCorrection).contains("navy is the accent"))
        let original = try #require(store.selectedMemory.first { $0.entryID == id })
        #expect(try store.updateMemory(original, fact: "coral is the accent", revision: store.taskRevision()))
        let corrected = try #require(presentation.current(for: store))
        #expect(renderedText(corrected).contains("coral is the accent"))
        #expect(!renderedText(corrected).contains("navy is the accent"))

        store.setPrivate(true)
        #expect(presentation.current(for: store) == nil)
        try fill(store, count: 15, prefix: "Private fixture")
        #expect(presentation.current(for: store) == nil)
        store.setPrivate(false)
        let correction = try #require(store.selectedMemory.first { $0.entryID == id })
        #expect(try store.updateMemory(correction, fact: nil, revision: store.taskRevision()))
        let forgotten = try #require(presentation.current(for: store))
        #expect(forgotten.sections.flatMap(\.items).allSatisfy { $0.id != id })
        #expect(!renderedText(forgotten).contains("is the accent"))
        let another = store.newConversation()
        try fill(store, count: 15, prefix: "Other chat")
        let otherSummary = try #require(presentation.current(for: store))
        #expect(otherSummary.conversationID == another)
        #expect(!renderedText(otherSummary).contains("Fixture turn"))

        store.select(chat)
        #expect(presentation.current(for: store)?.conversationID == chat)
        store.delete(chat)
        #expect(presentation.current(for: store)?.conversationID == another)
        #expect(store.clear())
        #expect(presentation.current(for: store) == nil)
    }

    @Test func stopsCompactionBeforeARunningTurnAndRejectsStaleHistory() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let store = ConversationStore(fileURL: url)
        let presentation = ConversationSummaryPresentation()
        _ = try append("First turn", to: store)
        let active = try #require(store.begin(goal: "Still working", mode: "guide"))
        try fill(store, count: 14)
        let summary = try #require(presentation.current(for: store))
        #expect(summary.compactedCount == 1)
        #expect(summary.sections.flatMap(\.items).allSatisfy { $0.id != active })

        store.finish(active, status: .stopped)
        #expect(presentation.current(for: store)?.compactedCount == 8)
        try FileManager.default.removeItem(at: url)
        #expect(presentation.revalidate(for: store) == nil)
        #expect(presentation.current(for: store) == nil)
        #expect(store.failure == nil)
    }

    @Test func collapsingEarlierTurnsRechecksSavedRevision() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("history.json")
        let store = ConversationStore(fileURL: url)
        let presentation = ConversationSummaryPresentation()
        let chat = store.newConversation()
        let id = try append("Remember that navy is the accent", to: store)
        try fill(store, count: 13)
        let memory = try #require(store.selectedMemory.first { $0.entryID == id })
        #expect(try store.updateMemory(memory, fact: "coral is the accent", revision: store.taskRevision()))

        presentation.toggleEarlierTurns(for: store, conversationID: chat)
        #expect(presentation.showsEarlierTurns)
        presentation.toggleEarlierTurns(for: store, conversationID: chat)
        #expect(!presentation.showsEarlierTurns)
        let summary = try #require(presentation.current(for: store))
        #expect(renderedText(summary).contains("coral is the accent"))

        presentation.toggleEarlierTurns(for: store, conversationID: chat)
        #expect(presentation.showsEarlierTurns)
        try FileManager.default.removeItem(at: url)
        presentation.toggleEarlierTurns(for: store, conversationID: chat)
        #expect(!presentation.showsEarlierTurns)
        #expect(presentation.current(for: store) == nil)
        #expect(store.failure == nil)
    }

    private func items(_ category: ConversationSummary.Category, in summary: ConversationSummary)
        -> [ConversationSummary.Item] {
        summary.sections.first { $0.id == category }?.items ?? []
    }

    private func renderedText(_ summary: ConversationSummary) -> String {
        summary.sections.flatMap(\.items).flatMap { [$0.goal ?? "", $0.detail] }.joined(separator: "\n")
    }

    private func append(_ goal: String, to store: ConversationStore, reply: String? = nil) throws -> UUID {
        let id = try #require(store.begin(goal: goal, mode: "guide"))
        if let reply { store.recordReply(reply, for: id) }
        store.finish(id, status: .completed)
        return id
    }

    private func fill(_ store: ConversationStore, count: Int, prefix: String = "Fixture turn") throws {
        for index in 1...count { _ = try append("\(prefix) \(index)", to: store) }
    }
}
