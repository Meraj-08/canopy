import Foundation
import Testing
@testable import Canopy

@MainActor
struct ConversationStoreTests {
    private func location() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            .appendingPathComponent("history.json")
    }

    @Test func pairedAuditsPersistInHistoryAndAreRemovedWithIt() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConversationStore(fileURL: url)
        let task = UUID()
        let first = "Paired agent ABCD1234"
        let second = "Paired agent ABCD4321"
        #expect(store.recordPairedObservation(task: task, agentLabel: first, view: .task))
        store.close()
        let reopened = ConversationStore(fileURL: url)
        #expect(reopened.recordPairedObservation(task: task, agentLabel: second, view: .window))
        reopened.close()

        let persisted = ConversationStore(fileURL: url)
        let entry = try #require(persisted.conversations.first?.entries.first)
        #expect(entry.target == nil && entry.reply == nil && entry.receiptID == nil)
        #expect(entry.steps.map(\.summary) == ["Paired agent ABCD1234 was allowed to read task steps and results",
                                               "Paired agent ABCD4321 was allowed to read a shared window description"])
        persisted.delete(task)
        persisted.close()

        let cleared = ConversationStore(fileURL: url)
        try #require(cleared.ownsHistory && cleared.failure == nil)
        #expect(cleared.conversations.isEmpty)
        cleared.setPrivate(true)
        #expect(!cleared.recordPairedObservation(task: task, agentLabel: first, view: .task))
        #expect(!ConversationStore(inMemory: true).recordPairedObservation(task: task, agentLabel: first, view: .task))
    }

    @Test func persistsMinimalHistoryAndRecoversInterruptedTasks() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConversationStore(fileURL: url)
        let thread = store.newConversation()
        let request = UUID()
        let id = try #require(store.begin(goal: "Open Notes, token: confidential", target: "Notes", mode: "Guide",
                                          requestID: request))
        store.recordReply("Done. Bearer abcdef12345", for: id)
        store.recordStep(.init(id: "step-1", summary: "Readback pending", verification: .pending), for: id)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        #expect((attributes[.posixPermissions] as? Int) == 0o600)
        let directoryAttributes = try FileManager.default.attributesOfItem(atPath: url.deletingLastPathComponent().path)
        #expect((directoryAttributes[.posixPermissions] as? Int) == 0o700)
        let raw = try String(contentsOf: url, encoding: .utf8)
        #expect(!raw.contains("confidential"))
        #expect(!raw.contains("abcdef12345"))

        store.close()
        let reopened = ConversationStore(fileURL: url)
        #expect(reopened.selectedID == thread)
        let entry = try #require(reopened.selectedConversation?.entries.last)
        #expect(entry.id == id)
        #expect(entry.status == .interrupted)
        #expect(entry.steps.last?.verification == .uncertain)
        #expect(entry.target == "Notes")
        #expect(entry.mode == "Guide")
        #expect(reopened.begin(goal: "Replay", mode: "Guide", requestID: request) == nil)
        reopened.finish(id, status: .completed, receiptID: "late")
        #expect(reopened.selectedConversation?.entries.last?.status == .interrupted)
        #expect(reopened.reviewForReuse(entryID: id, includeReply: true)?.contains("Previous written reply") == true)
    }

    @Test func privateModeDoesNotSaveOrAcceptStaleUpdates() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConversationStore(fileURL: url)
        let id = try #require(store.begin(goal: "Saved", mode: "Guide"))
        let selection = store.selectedID
        store.setPrivate(true)
        let publicData = try Data(contentsOf: url)
        #expect(store.conversations.isEmpty)
        let privateID = try #require(store.begin(goal: "Private request", mode: "Drive"))
        store.recordReply("Private reply", for: privateID)
        store.finish(id, status: .completed)
        #expect(try Data(contentsOf: url) == publicData)
        store.setPrivate(false)
        store.finish(privateID, status: .completed)
        #expect(store.selectedID == selection)
        #expect(store.selectedConversation?.entries.last?.status == .interrupted)
        #expect(store.search("private").isEmpty)
        #expect(try Data(contentsOf: url) == publicData)
    }

    @Test func updatesUseTheirOriginalConversationAndDoNotReplay() throws {
        let store = ConversationStore(inMemory: true)
        let request = UUID()
        let first = store.newConversation()
        let id = try #require(store.begin(goal: "First", mode: "Dry run", requestID: request))
        let second = store.newConversation()
        store.rename(second, to: "Next")
        #expect(store.search("next").map(\.id) == [second])
        store.recordStep(.init(id: "same", summary: "Pending", verification: .pending), for: id)
        store.recordStep(.init(id: "same", summary: "Verified", verification: .verified), for: id)
        store.recordStep(.init(id: "same", summary: "Late refusal", verification: .refused), for: id)
        store.finish(id, status: .preview, receiptID: "receipt-1")
        store.finish(id, status: .failed)
        #expect(store.selectedID == second)
        store.select(first)
        let entry = try #require(store.selectedConversation?.entries.last)
        #expect(entry.status == .preview)
        #expect(entry.receiptID == "receipt-1")
        #expect(entry.steps.map(\.summary) == ["Verified"])
        store.delete(first)
        store.recordReply("Late", for: id)
        #expect(store.begin(goal: "Duplicate", mode: "Dry run", requestID: request) == nil)
        #expect(store.search("Late").isEmpty)
    }

    @Test func emptyChatsDoNotEvictTasksAndActiveEntriesStayVisible() throws {
        let store = ConversationStore(inMemory: true)
        for index in 0..<30 {
            store.newConversation()
            let id = try #require(store.begin(goal: "Task \(index)", mode: "Guide"))
            store.finish(id, status: .stopped)
        }
        for _ in 0..<10 { store.newConversation() }
        #expect(store.conversations.flatMap(\.entries).count == 30)
        #expect(store.search("Task 0").count == 1)

        let active = ConversationStore(inMemory: true)
        for index in 0..<100 {
            #expect(active.begin(goal: "Active \(index)", mode: "Guide") != nil)
        }
        #expect(active.begin(goal: "Overflow", mode: "Guide") == nil)
        #expect(active.selectedConversation?.entries.count == 100)
    }

    @Test func corruptHistoryIsPreservedUntilExplicitlyCleared() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let badData = Data("corrupt".utf8)
        try ConversationHistoryFile(url: url).write(badData)
        let store = ConversationStore(fileURL: url)
        #expect(store.storageError != nil)
        #expect(store.begin(goal: "Replacement", mode: "Guide") == nil)
        #expect(try Data(contentsOf: url) == badData)
        let staging = url.deletingLastPathComponent().appendingPathComponent(".history.ABC123")
        try badData.write(to: staging)
        store.clear()
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(store.begin(goal: "Replacement", mode: "Guide") != nil)
    }

    @Test func selectionCallbackSeesCommittedExplicitChanges() throws {
        let store = ConversationStore(inMemory: true)
        var selections: [UUID?] = []
        var privateStates: [Bool] = []
        store.onSelectionChange = { [weak store] in
            guard let store else { return }
            selections.append(store.selectedID)
            privateStates.append(store.isPrivate)
        }

        let id = try #require(store.begin(goal: "Implicit selection", mode: "Guide"))
        let first = try #require(store.selectedID)
        store.finish(id, status: .blocked)
        #expect(selections.isEmpty)
        let second = store.newConversation()
        store.select(second)
        store.select(first)
        store.delete(second)
        store.delete(first)
        store.setPrivate(true)
        store.clear()
        store.setPrivate(false)
        #expect(selections == [second, first, nil, nil, nil, nil])
        #expect(privateStates == [false, false, false, true, true, false])
    }

    @Test func blockedUncertainAndPreviewOutcomesSurviveRelaunch() throws {
        let url = location()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConversationStore(fileURL: url)
        let statuses: [ConversationEntry.Status] = [.blocked, .uncertain, .preview, .completed]
        for status in statuses {
            let id = try #require(store.begin(goal: status.rawValue, mode: "Guide"))
            store.finish(id, status: status)
        }
        store.close()
        let reopened = ConversationStore(fileURL: url)
        #expect(reopened.selectedConversation?.entries.map(\.status) == statuses)
    }
}
