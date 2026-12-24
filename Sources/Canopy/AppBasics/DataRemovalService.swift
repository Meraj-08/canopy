import CanopyBrainClient
import CanopyEngine
import Darwin
import Foundation

enum RemovalCategory: String, CaseIterable, Identifiable, Sendable {
    case history
    case notes
    case keys

    var id: String { rawValue }

    var buttonTitle: String {
        switch self {
        case .history: "Delete history…"
        case .notes: "Delete notes…"
        case .keys: "Delete API keys…"
        }
    }

    var confirmationTitle: String {
        switch self {
        case .history: "Delete all saved history?"
        case .notes: "Delete all notes about apps?"
        case .keys: "Delete all saved API keys?"
        }
    }

    var confirmationMessage: String {
        switch self {
        case .history:
            "This deletes your saved tasks and run records on this Mac. Notes, API keys, and settings are not touched. This can’t be undone."
        case .notes:
            "This deletes your saved notes about apps from Keychain. Task history and API keys are not touched. This can’t be undone."
        case .keys:
            "This deletes all saved model API keys from Keychain. Task history and notes are not touched. This can’t be undone."
        }
    }

    var confirmButtonTitle: String {
        switch self {
        case .history: "Delete history"
        case .notes: "Delete notes"
        case .keys: "Delete API keys"
        }
    }
}

/// Single-use confirmation bound to one specific removal category so confirming one category
/// can never delete another category or replay a stale confirmation.
struct RemovalConfirmation: Identifiable, Equatable, Sendable {
    let id: UUID
    let category: RemovalCategory

    var title: String { category.confirmationTitle }
    var message: String { category.confirmationMessage }
    var confirmButtonTitle: String { category.confirmButtonTitle }
    var cancelButtonTitle: String { "Cancel" }
}

/// Separate single-use confirmation required before clearing unresolved run-history records.
struct UnresolvedHistoryConfirmation: Identifiable, Equatable, Sendable {
    let id: UUID
    let preservedCount: Int

    var title: String {
        preservedCount == 1
            ? "Clear 1 unresolved record?"
            : "Clear \(preservedCount) unresolved records?"
    }

    var message: String {
        preservedCount == 1
            ? "Kept 1 record of a step that may have changed something. Check the app before clearing it. This can’t be undone."
            : "Kept \(preservedCount) records of steps that may have changed something. Check the apps before clearing them. This can’t be undone."
    }

    var confirmButtonTitle: String { "Clear unresolved records" }
    var cancelButtonTitle: String { "Cancel" }
}

struct RemovalResult: Equatable, Sendable {
    let category: RemovalCategory
    let removedItems: Int
    let preservedUnresolvedCount: Int
    let message: String

    var needsUnresolvedConfirmation: Bool {
        preservedUnresolvedCount > 0
    }

    init(
        category: RemovalCategory,
        removedItems: Int,
        preservedUnresolvedCount: Int = 0,
        message: String
    ) {
        self.category = category
        self.removedItems = removedItems
        self.preservedUnresolvedCount = preservedUnresolvedCount
        self.message = message
    }
}

enum RemovalError: LocalizedError, Equatable, Sendable {
    case confirmationMismatch
    case confirmationExpired
    case deleteFailed(String)

    var errorDescription: String? {
        switch self {
        case .confirmationMismatch:
            "The confirmation didn’t match what you asked to delete. Nothing was changed."
        case .confirmationExpired:
            "That confirmation was already used or cancelled. Ask again if you still want to delete."
        case .deleteFailed(let detail):
            detail
        }
    }
}

/// Points to the stores `DataRemovalService` operates on.
/// Production uses `DataRemovalStore.live()`; tests pass isolated temporary directories and `InMemorySecretStore`.
struct DataRemovalStore: Sendable {
    let anchorDirectory: URL?
    let conversationsDirectory: URL
    let runHistoryDirectory: URL
    let usesDefaultRunHistoryArchive: Bool
    let notesStore: any SecretStoring
    let notesAccount: String
    let apiKeysStore: any SecretStoring
    let apiKeyAccounts: [String]

    init(
        anchorDirectory: URL? = nil,
        conversationsDirectory: URL,
        runHistoryDirectory: URL,
        usesDefaultRunHistoryArchive: Bool = false,
        notesStore: any SecretStoring,
        notesAccount: String = "app-notes-v1",
        apiKeysStore: any SecretStoring,
        apiKeyAccounts: [String] = BrainProcessManager.knownKeyEnvVars
    ) {
        self.anchorDirectory = anchorDirectory
        self.conversationsDirectory = conversationsDirectory
        self.runHistoryDirectory = runHistoryDirectory
        self.usesDefaultRunHistoryArchive = usesDefaultRunHistoryArchive
        self.notesStore = notesStore
        self.notesAccount = notesAccount
        self.apiKeysStore = apiKeysStore
        self.apiKeyAccounts = apiKeyAccounts
    }

    static func live() -> DataRemovalStore {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let appSupport = home.appendingPathComponent("Library/Application Support/Canopy", isDirectory: true)
        return DataRemovalStore(
            anchorDirectory: home,
            conversationsDirectory: appSupport.appendingPathComponent("Conversations", isDirectory: true),
            runHistoryDirectory: appSupport.appendingPathComponent("RunHistory", isDirectory: true),
            usesDefaultRunHistoryArchive: true,
            notesStore: KeychainStore(service: "com.canopy.app-notes"),
            apiKeysStore: KeychainStore(service: "com.canopy.brain.apikeys")
        )
    }
}

/// Deletes saved history, app notes, and API keys independently, each behind its own confirmation.
@MainActor
final class DataRemovalService: ObservableObject {
    typealias DirectoryEntryReader = (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>?

    @Published private(set) var pendingConfirmation: RemovalConfirmation?
    @Published private(set) var pendingUnresolvedHistoryConfirmation: UnresolvedHistoryConfirmation?
    @Published private(set) var lastResult: RemovalResult?
    @Published private(set) var lastError: String?

    private let store: DataRemovalStore
    private let onDeleted: @MainActor (RemovalCategory) -> Void
    private let onRunHistoryCleared: @MainActor () -> Void
    private let readDirectoryEntry: DirectoryEntryReader
    private var activeConfirmation: RemovalConfirmation?
    private var activeUnresolvedConfirmation: UnresolvedHistoryConfirmation?

    init(
        store: DataRemovalStore = .live(),
        onDeleted: @escaping @MainActor (RemovalCategory) -> Void = { _ in },
        onRunHistoryCleared: @escaping @MainActor () -> Void = {},
        readDirectoryEntry: @escaping DirectoryEntryReader = { Darwin.readdir($0) }
    ) {
        self.store = store
        self.onDeleted = onDeleted
        self.onRunHistoryCleared = onRunHistoryCleared
        self.readDirectoryEntry = readDirectoryEntry
    }

    /// Starts the confirmation flow for one category (for SwiftUI `.confirmationDialog` binding).
    /// Issuing a new confirmation invalidates any earlier pending confirmation.
    @discardableResult
    func requestDeletion(of category: RemovalCategory) -> RemovalConfirmation {
        lastError = nil
        activeUnresolvedConfirmation = nil
        pendingUnresolvedHistoryConfirmation = nil
        let token = RemovalConfirmation(id: UUID(), category: category)
        activeConfirmation = token
        pendingConfirmation = token
        return token
    }

    func cancelPendingDeletion() {
        activeConfirmation = nil
        pendingConfirmation = nil
        activeUnresolvedConfirmation = nil
        pendingUnresolvedHistoryConfirmation = nil
    }

    @discardableResult
    func confirmPendingDeletion() throws -> RemovalResult {
        guard let pending = pendingConfirmation else {
            throw RemovalError.confirmationExpired
        }
        return try delete(pending.category, confirmation: pending)
    }

    /// Requests a separate confirmation to remove unresolved run-history records that
    /// `ReceiptArchive.clear(acknowledgeUnresolved: false)` preserved.
    @discardableResult
    func requestUnresolvedHistoryDeletion(preservedCount: Int) -> UnresolvedHistoryConfirmation {
        lastError = nil
        activeConfirmation = nil
        pendingConfirmation = nil
        let token = UnresolvedHistoryConfirmation(id: UUID(), preservedCount: max(1, preservedCount))
        activeUnresolvedConfirmation = token
        pendingUnresolvedHistoryConfirmation = token
        return token
    }

    func cancelPendingUnresolvedHistoryDeletion() {
        activeUnresolvedConfirmation = nil
        pendingUnresolvedHistoryConfirmation = nil
    }

    @discardableResult
    func confirmPendingUnresolvedHistoryDeletion() throws -> RemovalResult {
        guard let pending = pendingUnresolvedHistoryConfirmation else {
            throw RemovalError.confirmationExpired
        }
        return try deleteUnresolvedHistory(confirmation: pending)
    }

    /// Executes deletion for `category` only when presented with the active, unused `RemovalConfirmation`.
    /// For `.history`, run history is cleared via `ReceiptArchive.clear(acknowledgeUnresolved: false)`,
    /// preserving any unresolved effects behind a separate confirmation.
    @discardableResult
    func delete(_ category: RemovalCategory, confirmation: RemovalConfirmation) throws -> RemovalResult {
        guard let active = activeConfirmation, active.id == confirmation.id else {
            lastError = RemovalError.confirmationExpired.errorDescription
            throw RemovalError.confirmationExpired
        }
        guard confirmation.category == category, active.category == category else {
            lastError = RemovalError.confirmationMismatch.errorDescription
            throw RemovalError.confirmationMismatch
        }
        activeConfirmation = nil
        pendingConfirmation = nil

        lastError = nil
        let result: RemovalResult
        switch category {
        case .history:
            result = try deleteHistory(acknowledgeUnresolved: false)
        case .notes:
            let count = try deleteNotesItem()
            result = RemovalResult(
                category: .notes,
                removedItems: count,
                message: Self.completionMessage(for: .notes, removedCount: count, preservedUnresolved: 0)
            )
        case .keys:
            let count = try deleteAPIKeyItems()
            result = RemovalResult(
                category: .keys,
                removedItems: count,
                message: Self.completionMessage(for: .keys, removedCount: count, preservedUnresolved: 0)
            )
        }

        lastResult = result
        onDeleted(category)
        return result
    }

    /// Clears unresolved run-history records only after presenting a valid, unused
    /// `UnresolvedHistoryConfirmation`.
    @discardableResult
    func deleteUnresolvedHistory(confirmation: UnresolvedHistoryConfirmation) throws -> RemovalResult {
        guard let active = activeUnresolvedConfirmation, active.id == confirmation.id else {
            lastError = RemovalError.confirmationExpired.errorDescription
            throw RemovalError.confirmationExpired
        }
        activeUnresolvedConfirmation = nil
        pendingUnresolvedHistoryConfirmation = nil

        lastError = nil
        let result = try deleteHistory(acknowledgeUnresolved: true)
        lastResult = result
        onDeleted(.history)
        return result
    }

    private func makeRunHistoryArchive() -> ReceiptArchive {
        store.usesDefaultRunHistoryArchive
            ? ReceiptArchive()
            : ReceiptArchive(directory: store.runHistoryDirectory)
    }

    private func deleteHistory(acknowledgeUnresolved: Bool) throws -> RemovalResult {
        // Preflight-open and validate both directories before deleting anything so
        // an invalid, symlinked, wrong-type, or unreadable path fails with nothing changed.
        let conversationsFD = try openVerifiedHistoryDirectory(store.conversationsDirectory)
        defer { if let conversationsFD { Darwin.close(conversationsFD) } }

        let runHistoryFD = try openVerifiedHistoryDirectory(store.runHistoryDirectory)
        if let runHistoryFD { Darwin.close(runHistoryFD) }

        let conversationFiles: [String]
        if let conversationsFD {
            conversationFiles = try listRegularFiles(in: conversationsFD, matching: Self.isAllowedConversationFile)
        } else {
            conversationFiles = []
        }

        var removed = 0
        if let conversationsFD {
            for name in conversationFiles {
                if Darwin.unlinkat(conversationsFD, name, 0) != 0 {
                    if errno == ENOENT { continue }
                    let message = removed == 0
                        ? "Couldn’t delete history files. Check folder permissions and try again. Nothing was changed."
                        : "Deleted \(removed) history \(removed == 1 ? "file" : "files"), but couldn’t finish removing all of them. Check folder permissions and try again."
                    lastError = message
                    throw RemovalError.deleteFailed(message)
                }
                removed += 1
            }
        }

        let archive = makeRunHistoryArchive()
        let report: ReceiptArchive.HistoryClearReport
        do {
            report = try archive.clear(acknowledgeUnresolved: acknowledgeUnresolved)
        } catch {
            let message = removed == 0
                ? "Couldn’t clear run history. Nothing was changed."
                : "Deleted saved conversation history, but couldn’t clear run history. Check folder permissions and try again."
            lastError = message
            throw RemovalError.deleteFailed(message)
        }

        postRunHistoryClearedNotification()

        removed += report.removedReceipts
        if report.preservedUnresolved > 0 {
            _ = requestUnresolvedHistoryDeletion(preservedCount: report.preservedUnresolved)
        }
        return RemovalResult(
            category: .history,
            removedItems: removed,
            preservedUnresolvedCount: report.preservedUnresolved,
            message: Self.completionMessage(
                for: .history,
                removedCount: removed,
                preservedUnresolved: report.preservedUnresolved
            )
        )
    }

    private func postRunHistoryClearedNotification() {
        // TODO(#99): Post RunHistory's notification once PR #99 merges `.runHistoryCleared` onto main:
        // NotificationCenter.default.post(name: .runHistoryCleared, object: nil)
        onRunHistoryCleared()
    }

    /// Walks from the anchor directory with `O_NOFOLLOW` so symlinks, non-directories,
    /// wrong owners, or permission failures are never silently skipped or followed outside Canopy.
    private func openVerifiedHistoryDirectory(_ targetURL: URL) throws -> Int32? {
        let target = targetURL.standardizedFileURL
        let anchor = (store.anchorDirectory ?? target.deletingLastPathComponent().deletingLastPathComponent()).standardizedFileURL
        let anchorComponents = anchor.pathComponents
        let targetComponents = target.pathComponents
        guard targetComponents.count > anchorComponents.count,
              Array(targetComponents.prefix(anchorComponents.count)) == anchorComponents else {
            let message = "History folder path is outside Canopy’s storage directory. Nothing was changed."
            lastError = message
            throw RemovalError.deleteFailed(message)
        }

        let relativeComponents = Array(targetComponents.dropFirst(anchorComponents.count))
        var fd = Darwin.open(anchor.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            let message = "Couldn’t open Canopy’s storage folder safely. Nothing was changed."
            lastError = message
            throw RemovalError.deleteFailed(message)
        }

        for component in relativeComponents {
            guard !component.isEmpty, component != ".", component != "..", !component.utf8.contains(0) else {
                Darwin.close(fd)
                let message = "History folder path is invalid. Nothing was changed."
                lastError = message
                throw RemovalError.deleteFailed(message)
            }
            let next = Darwin.openat(fd, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            Darwin.close(fd)
            if next < 0 {
                if errno == ENOENT { return nil }
                let message = "Couldn’t access Canopy’s history folder safely. Nothing was changed."
                lastError = message
                throw RemovalError.deleteFailed(message)
            }
            var info = stat()
            guard Darwin.fstat(next, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFDIR,
                  info.st_uid == Darwin.geteuid() else {
                Darwin.close(next)
                let message = "History folder ownership or type could not be verified. Nothing was changed."
                lastError = message
                throw RemovalError.deleteFailed(message)
            }
            fd = next
        }
        return fd
    }

    private func listRegularFiles(in dirFD: Int32, matching allow: (String) -> Bool) throws -> [String] {
        let scanFD = Darwin.dup(dirFD)
        guard scanFD >= 0, let stream = Darwin.fdopendir(scanFD) else {
            if scanFD >= 0 { Darwin.close(scanFD) }
            let message = "Couldn’t read Canopy’s history folder. Nothing was changed."
            lastError = message
            throw RemovalError.deleteFailed(message)
        }
        defer { Darwin.closedir(stream) }

        var names: [String] = []
        while true {
            Darwin.errno = 0
            guard let entry = readDirectoryEntry(stream) else {
                if Darwin.errno != 0 {
                    let message = "Couldn’t read Canopy’s history folder. Nothing was changed."
                    lastError = message
                    throw RemovalError.deleteFailed(message)
                }
                break
            }
            let name = withUnsafeBytes(of: entry.pointee.d_name) { raw -> String in
                guard let base = raw.baseAddress?.assumingMemoryBound(to: CChar.self) else { return "" }
                return String(cString: base)
            }
            if name.isEmpty || name == "." || name == ".." { continue }
            guard allow(name) else { continue }
            var info = stat()
            guard Darwin.fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                let message = "Couldn’t inspect history files safely. Nothing was changed."
                lastError = message
                throw RemovalError.deleteFailed(message)
            }
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == Darwin.geteuid() else {
                continue
            }
            names.append(name)
        }
        return names
    }

    private static func isAllowedConversationFile(_ name: String) -> Bool {
        name == "history.json" || (name.hasPrefix(".history.") && name.utf8.count == 15)
    }

    private func deleteNotesItem() throws -> Int {
        do {
            let existed = try store.notesStore.getSecret(for: store.notesAccount) != nil
            try store.notesStore.deleteSecret(for: store.notesAccount)
            return existed ? 1 : 0
        } catch {
            let message = "Couldn’t delete notes from Keychain. Nothing else was changed."
            lastError = message
            throw RemovalError.deleteFailed(message)
        }
    }

    private func deleteAPIKeyItems() throws -> Int {
        var removed = 0
        for account in store.apiKeyAccounts {
            do {
                let existed = try store.apiKeysStore.getSecret(for: account) != nil
                try store.apiKeysStore.deleteSecret(for: account)
                if existed { removed += 1 }
            } catch {
                let message = "Couldn’t delete all API keys from Keychain. Try removing remaining keys in Keychain Access."
                lastError = message
                throw RemovalError.deleteFailed(message)
            }
        }
        return removed
    }

    private static func completionMessage(
        for category: RemovalCategory,
        removedCount: Int,
        preservedUnresolved: Int
    ) -> String {
        switch category {
        case .history:
            if preservedUnresolved > 0 {
                let kept = preservedUnresolved == 1
                    ? "Kept 1 record of a step that may have changed something."
                    : "Kept \(preservedUnresolved) records of steps that may have changed something."
                return removedCount == 0 ? kept : "Deleted saved history on this Mac. \(kept)"
            }
            return removedCount == 0
                ? "No saved history files were found."
                : "Deleted saved history on this Mac."
        case .notes:
            return removedCount == 0
                ? "No saved notes about apps were found."
                : "Deleted saved notes about apps."
        case .keys:
            return removedCount == 0
                ? "No saved API keys were found."
                : "Deleted \(removedCount) saved API \(removedCount == 1 ? "key" : "keys")."
        }
    }
}
