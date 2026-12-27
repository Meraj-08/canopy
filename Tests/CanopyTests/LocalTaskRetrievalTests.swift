import Foundation
import Testing
@testable import Canopy

@MainActor
struct LocalTaskRetrievalTests {
    @discardableResult
    private func save(_ goal: String, in store: ConversationStore) throws -> UUID {
        let id = try #require(store.begin(goal: goal, mode: "guide"))
        store.finish(id, status: .completed)
        return id
    }

    @Test func paraphraseRecallAtOneAndNegativeQueries() throws {
        let store = ConversationStore(inMemory: true)
        let examples = [
            ("Compose an email to Mira", "writing mail to Mira"),
            ("Schedule a design meeting", "book design appointment"),
            ("Create the launch presentation", "make launch slide deck"),
            ("Find the travel invoices", "locate trip bills"),
            ("Delete duplicate photos", "remove duplicate pictures"),
            ("Summarize the budget document", "budget doc recap"),
            ("Open the project folder", "launch project directory"),
            ("Update the budget spreadsheet", "modify budget worksheet"),
            ("Move images from Alpha to Beta", "relocate photos from Alpha to Beta"),
            ("Search for flights", "look up plane tickets"),
            ("Cancel the design meeting", "canceled design appointment"),
            ("Make a folder for 2025", "create 2025 directory"),
        ]
        let expected = try examples.map { try save($0.0, in: store) }
        try save("Do not send email to Mira", in: store)
        try save("Send email to Theo from Mira", in: store)
        try save("Read email from Mira to Theo", in: store)
        try save("Find the travel photos", in: store)
        try save("Find the travel book", in: store)
        try save("Don’t cancel the conference", in: store)
        try save("Open the budget document", in: store)
        let records = store.selectedMemory
        try #require(records.count == examples.count + 7)
        var correct = 0
        for ((_, query), id) in zip(examples, expected) {
            let hits = LocalTaskRetrieval.rank(query, in: records)
            if hits.first?.entryID == id { correct += 1 }
            #expect(hits.map(\.entryID) == [id], "Query \(query)")
        }
        #expect(correct == examples.count)
        let misses = [
            "pay trip invoices", "design review meeting", "email to Amir", "send mail to Mira",
            "move photos from Beta to Alpha", "create 2026 folder", "delete travel pictures",
            "find trip billboards", "flight cancellations", "open budget spreadsheet",
            "open presentation", "find travel schedule", "cancel conference", "read mail from Theo",
            "create payroll presentation", "gardening", "for the", "", "!!!",
        ]
        for query in misses {
            #expect(LocalTaskRetrieval.rank(query, in: records).isEmpty, "Query \(query)")
        }
    }

    @Test func aLabelMustMatchTheRequestedProject() throws {
        let store = ConversationStore(inMemory: true)
        let query = try #require(LocalTaskRetrieval.topic(in: "Search my history for Project A"))
        try save("Open Project B", in: store)
        #expect(LocalTaskRetrieval.rank(query, in: store.selectedMemory).isEmpty)
        let expected = try save("Open Project A notes", in: store)
        let other = try save("Open Project B in folder A", in: store)
        for _ in 0..<4 { try save("Open Project B", in: store) }
        let records = store.selectedMemory
        #expect(LocalTaskRetrieval.rank(query, in: records, limit: 3).map(\.entryID) == [expected])
        #expect(LocalTaskRetrieval.rank("launch project a", in: records).map(\.entryID) == [expected])
        #expect(LocalTaskRetrieval.rank("directory A", in: records).map(\.entryID) == [other])
        #expect(LocalTaskRetrieval.rank("directory B", in: records).isEmpty)
        #expect(!LocalTaskRetrieval.rank("open a project", in: records).isEmpty)
        let folderB = try save("Open Project C in folder B", in: store)
        #expect(LocalTaskRetrieval.rank("directory b", in: store.selectedMemory).map(\.entryID) == [folderB])
        #expect(LocalTaskRetrieval.rank("directory C", in: store.selectedMemory).isEmpty)
    }

    @Test func literalThenParaphraseThenRecencyWithStableTies() throws {
        var now = Date(timeIntervalSince1970: 42)
        let store = ConversationStore(inMemory: true, now: { now })
        let exact = try save("Find invoices", in: store)
        let verbose = try save("Find invoices for June", in: store)
        now.addTimeInterval(30)
        let recent = try save("Locate bills", in: store)
        now.addTimeInterval(-10)
        let first = try save("Locate bills", in: store)
        let second = try save("Locate bills", in: store)
        let records = store.selectedMemory
        let ranked = LocalTaskRetrieval.rank("FIND invoices!", in: records)
        #expect(ranked.map(\.entryID) == [exact, verbose, recent, second, first])
        #expect(LocalTaskRetrieval.rank("find invoices", in: records, limit: 1).map(\.entryID) == [exact])
        #expect(LocalTaskRetrieval.rank("invoices", in: records, limit: 0).isEmpty)
        #expect(LocalTaskRetrieval.rank("invoices", in: records, limit: -1).isEmpty)
    }

    @Test func topicPromptsLeaveCalendarFollowUpsAndNewWorkAlone() {
        for prompt in ["Search my history for travel", "find previous tasks related to travel",
                       "Hey Pip, what did we do about travel", "please show me my tasks about travel"] {
            #expect(LocalTaskRetrieval.topic(in: prompt) == "travel")
        }
        for prompt in ["What did we do yesterday?", "Specifically in Notes", "Resume",
                       "Find travel invoices", "Search the web for tasks about travel",
                       "Write a note saying search history for travel"] {
            #expect(LocalTaskRetrieval.topic(in: prompt) == nil)
        }
    }

    @Test func searchUsesOnlyCurrentAuthorizedGoals() throws {
        let store = ConversationStore(inMemory: true)
        let selected = store.newConversation()
        let id = try #require(store.begin(goal: "Open Notes", target: "Jasmine", mode: "guide"))
        store.recordReply("Jasmine", for: id)
        store.recordStep(.init(id: "1", summary: "Jasmine", verification: .verified), for: id)
        store.finish(id, status: .completed)
        try save("Jasmine password: hidden", in: store)
        try save("Approve Jasmine", in: store)
        let excluded = try #require(store.begin(goal: "Jasmine", mode: "guide", excludeFromMemory: true))
        store.finish(excluded, status: .completed)
        func hits(_ query: String) -> [ConversationMemory] {
            LocalTaskRetrieval.rank(query, in: store.selectedMemory)
        }
        #expect(hits("Jasmine").isEmpty)
        let fact = try save("Remember that Jasmine prefers tea", in: store)
        let original = try #require(hits("tea").first)
        #expect(original.entryID == fact)
        let revision = try store.taskRevision()
        try #require(store.updateMemory(original, fact: "Jasmine prefers coffee", revision: revision))
        #expect(hits("tea").isEmpty)
        let corrected = try #require(hits("coffee").first)
        let next = try store.taskRevision()
        try #require(store.updateMemory(corrected, fact: nil, revision: next))
        #expect(hits("coffee").isEmpty)
        store.newConversation()
        #expect(hits("launch Notes").isEmpty)
        store.select(selected)
        #expect(hits("launch Notes").map(\.entryID) == [id])
        store.setPrivate(true)
        try save("Open Notes", in: store)
        #expect(hits("launch Notes").isEmpty)
        store.setPrivate(false)
        store.delete(selected)
        #expect(hits("launch Notes").isEmpty)
    }
}
