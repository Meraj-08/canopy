import CanopyBrainClient
import Foundation
import SQLite3
import Testing
@testable import Canopy

@MainActor
struct BrainHistoryTests {
    @Test func failedJournalClearPreservesSavedHistory() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Conversations/history.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let store = ConversationStore(fileURL: url)
        store.newConversation()
        try Data("broken".utf8).write(to: root.appendingPathComponent("journal.sqlite"))
        #expect(!store.clear())
        #expect(store.failure == .clear)
    }
}

extension BrainHistoryTests {
    @Test func offlineClearSignalsBrainAndFailsWithoutCleanup() throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        try #require(sqlite3_open(root.appendingPathComponent("journal.sqlite").path, &db) == SQLITE_OK)
        let setup = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE history_control(id, generation, automatic);
            INSERT INTO history_control VALUES(1,0,1);
            CREATE TABLE action_journal(id);
            INSERT INTO action_journal VALUES(1);
            """
        try #require(sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK)
        #expect(throws: BrainHistory.Failure.self) { try BrainHistory.clear(beside: root) }
        let trigger = """
            CREATE TRIGGER clear_brain_history AFTER UPDATE OF generation ON history_control
            BEGIN DELETE FROM action_journal; END
            """
        try #require(sqlite3_exec(db, trigger, nil, nil, nil) == SQLITE_OK)
        try BrainHistory.clear(beside: root)
        #expect(sqlite3_exec(db, "DELETE FROM action_journal", nil, nil, nil) == SQLITE_OK)
        #expect(sqlite3_changes(db) == 0)
    }

    @Test func onlyDedicatedNoticeOnCurrentSocketOffersRelease() {
        let id = UUID()
        let wire = #"{"type":"history.check","session":"s","data":{"kind":"canvas","app":"com.example.Draw","token":"\#(id)"}}"#
        #expect(HistoryCheck(wire: wire, session: "other") == nil)
        #expect(HistoryCheck(wire: wire.replacingOccurrences(of: "history.check", with: "assistant.text"), session: "s") == nil)
        guard case .check(let token, let message, _) = HistoryCheck(wire: wire, session: "s") else {
            Issue.record("Missing check")
            return
        }
        #expect(id == token)
        #expect(message.contains("com.example.Draw"))
        #expect(message.contains("stroke"))
    }
}
