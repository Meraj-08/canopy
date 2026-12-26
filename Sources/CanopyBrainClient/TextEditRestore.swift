import ApplicationServices
import Foundation

/// Section 4: in-memory restore for silent plain-text replacements in TextEdit.
/// Restores only while the document still holds the exact text Canopy wrote;
/// otherwise offers to copy the old text so later user edits are never clobbered.
@MainActor
package final class TextEditRestoreStore {
    package struct Snapshot: Equatable, Sendable, Identifiable {
        package let id: UUID
        package let documentName: String
        package let oldText: String
        package let writtenText: String
        package let createdAt: Date

        package init(id: UUID = UUID(), documentName: String, oldText: String, writtenText: String,
                     createdAt: Date = Date()) {
            self.id = id
            self.documentName = documentName
            self.oldText = oldText
            self.writtenText = writtenText
            self.createdAt = createdAt
        }
    }

    package enum Outcome: Equatable, Sendable {
        case restored(String)
        case changedCopyOffered(oldText: String)
        case unavailable(String)
    }

    private struct Entry {
        let snapshot: Snapshot
        let read: @MainActor () -> String?
        let write: @MainActor (String) -> Bool
    }

    private var entries: [Entry] = []

    package init() {}

    package var latest: Snapshot? { entries.last?.snapshot }

    package func clear() { entries.removeAll() }

    @discardableResult
    package func record(
        documentName: String, oldText: String, writtenText: String,
        read: @escaping @MainActor () -> String?,
        write: @escaping @MainActor (String) -> Bool
    ) -> Snapshot {
        let snap = Snapshot(documentName: documentName, oldText: oldText, writtenText: writtenText)
        entries.append(Entry(snapshot: snap, read: read, write: write))
        if entries.count > 20 { entries.removeFirst(entries.count - 20) }
        return snap
    }

    /// Restores the old text only if the document still matches `writtenText`
    /// byte-for-byte. If the user edited it since, offers the old text to copy.
    package func restore(id: UUID? = nil) -> Outcome {
        guard let index = (id.flatMap { target in entries.lastIndex(where: { $0.snapshot.id == target }) }
                            ?? (entries.isEmpty ? nil : entries.count - 1)) else {
            return .unavailable("There is nothing to restore.")
        }
        let entry = entries[index]
        guard let current = entry.read() else {
            return .changedCopyOffered(oldText: entry.snapshot.oldText)
        }
        guard current.utf8.elementsEqual(entry.snapshot.writtenText.utf8) else {
            return .changedCopyOffered(oldText: entry.snapshot.oldText)
        }
        guard entry.write(entry.snapshot.oldText),
              let after = entry.read(),
              after.utf8.elementsEqual(entry.snapshot.oldText.utf8) else {
            return .changedCopyOffered(oldText: entry.snapshot.oldText)
        }
        entries.remove(at: index)
        return .restored("Restored the previous text in “\(entry.snapshot.documentName)”.")
    }
}
