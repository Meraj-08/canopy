import Foundation
import SQLite3

public struct Journal: Sendable {
    public let url: URL

    public init(url: URL) { self.url = url }

    private func withDatabase<T>(_ body: (OpaquePointer) throws -> T) throws -> T {
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open(url.path, &handle) == SQLITE_OK, let db = handle else {
            throw Failure.unavailable
        }
        sqlite3_busy_timeout(db, 500)
        let setup = """
            PRAGMA synchronous=FULL;
            CREATE TABLE IF NOT EXISTS actions (
                id TEXT PRIMARY KEY, status TEXT NOT NULL, created INTEGER DEFAULT (unixepoch())
            );
            """
        guard sqlite3_exec(db, setup, nil, nil, nil) == SQLITE_OK else { throw Failure.unavailable }
        return try body(db)
    }

    enum Failure: Error { case unavailable }

    // Only internally generated UUIDs and enum values enter this database.
    func intent(_ id: UUID) throws {
        try execute("INSERT INTO actions(id,status) VALUES ('\(id.uuidString)','pending')")
    }

    func finish(_ id: UUID, _ outcome: Outcome) throws {
        try execute("UPDATE actions SET status='\(outcome.rawValue)' WHERE id='\(id.uuidString)' AND status='pending'")
    }

    private func execute(_ sql: String) throws {
        try withDatabase { db in
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, sqlite3_changes(db) == 1
            else { throw Failure.unavailable }
        }
    }

    public func unresolvedCount() throws -> Int {
        try withDatabase { db in
            var statement: OpaquePointer?
            defer { sqlite3_finalize(statement) }
            let query = "SELECT count(*) FROM actions WHERE status IN ('pending','unknown')"
            guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_ROW else { throw Failure.unavailable }
            return Int(sqlite3_column_int64(statement, 0))
        }
    }
}
