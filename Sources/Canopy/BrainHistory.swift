import Darwin
import Foundation
import SQLite3

/// Brain owns the cleanup trigger. Updating its control row works offline too.
/// Never create a database or silently accept a missing migration.
enum BrainHistory {
    enum Failure: Error { case unavailable, unsafeFile, open(Int32), update(Int32), missingCleanup, checkpoint(Int32) }

    static func clear(beside conversations: URL) throws {
        let root = conversations.lastPathComponent == "Conversations" ? conversations.deletingLastPathComponent() : conversations
        let url = root.appendingPathComponent("journal.sqlite")
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return }
            throw Failure.unavailable
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1 else {
            throw Failure.unsafeFile
        }
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        let opened = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW, nil)
        guard opened == SQLITE_OK, let db = handle else { throw Failure.open(opened) }
        sqlite3_busy_timeout(db, 100)
        let clear = """
            PRAGMA secure_delete=ON;
            UPDATE history_control SET generation=generation+1, automatic=0
            WHERE id=1 AND EXISTS (SELECT 1 FROM sqlite_master
                WHERE type='trigger' AND name='clear_brain_history' AND tbl_name='history_control');
            """
        let updated = sqlite3_exec(db, clear, nil, nil, nil)
        guard updated == SQLITE_OK else { throw Failure.update(updated) }
        guard sqlite3_changes(db) == 1 else { throw Failure.missingCleanup }
        let checkpoint = sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_TRUNCATE, nil, nil)
        guard checkpoint == SQLITE_OK else { throw Failure.checkpoint(checkpoint) }
    }
}
