import CanopyBrainClient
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

struct RemovalResult: Equatable, Sendable {
    let category: RemovalCategory
    let removedItems: Int
    let message: String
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
    let notesStore: any SecretStoring
    let notesAccount: String
    let apiKeysStore: any SecretStoring
    let apiKeyAccounts: [String]

    init(
        anchorDirectory: URL? = nil,
        conversationsDirectory: URL,
        runHistoryDirectory: URL,
        notesStore: any SecretStoring,
        notesAccount: String = "app-notes-v1",
        apiKeysStore: any SecretStoring,
        apiKeyAccounts: [String] = BrainProcessManager.knownKeyEnvVars
    ) {
        self.anchorDirectory = anchorDirectory
        self.conversationsDirectory = conversationsDirectory
        self.runHistoryDirectory = runHistoryDirectory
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
            notesStore: KeychainStore(service: "com.canopy.app-notes"),
            apiKeysStore: KeychainStore(service: "com.canopy.brain.apikeys")
        )
    }
}

/// Deletes saved history, app notes, and API keys independently, each behind its own confirmation.
@MainActor
final class DataRemovalService: ObservableObject {
    @Published private(set) var pendingConfirmation: RemovalConfirmation?
    @Published private(set) var lastResult: RemovalResult?
    @Published private(set) var lastError: String?

    private let store: DataRemovalStore
    private let onDeleted: @MainActor (RemovalCategory) -> Void
    private var activeConfirmation: RemovalConfirmation?

    init(
        store: DataRemovalStore = .live(),
        onDeleted: @escaping @MainActor (RemovalCategory) -> Void = { _ in }
    ) {
        self.store = store
        self.onDeleted = onDeleted
    }

    /// Starts the confirmation flow for one category (for SwiftUI `.confirmationDialog` binding).
    /// Issuing a new confirmation invalidates any earlier pending confirmation.
    @discardableResult
    func requestDeletion(of category: RemovalCategory) -> RemovalConfirmation {
        lastError = nil
        let token = RemovalConfirmation(id: UUID(), category: category)
        activeConfirmation = token
        pendingConfirmation = token
        return token
    }

    func cancelPendingDeletion() {
        activeConfirmation = nil
        pendingConfirmation = nil
    }

    @discardableResult
    func confirmPendingDeletion() throws -> RemovalResult {
        guard let pending = pendingConfirmation else {
            throw RemovalError.confirmationExpired
        }
        return try delete(pending.category, confirmation: pending)
    }

    /// Executes deletion for `category` only when presented with the active, unused `RemovalConfirmation`.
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
        let removedCount: Int
        switch category {
        case .history:
            removedCount = try deleteHistoryFiles()
        case .notes:
            removedCount = try deleteNotesItem()
        case .keys:
            removedCount = try deleteAPIKeyItems()
        }

        let result = RemovalResult(
            category: category,
            removedItems: removedCount,
            message: Self.completionMessage(for: category, removedCount: removedCount)
        )
        lastResult = result
        onDeleted(category)
        return result
    }

    private struct PinnedHistoryFolder {
        let fd: Int32
        let filesToUnlink: [String]
    }

    private func deleteHistoryFiles() throws -> Int {
        // Preflight-open and validate all history folders before unlinking any file so
        // an invalid, symlinked, or unreadable second folder fails before anything changes.
        var pinnedFolders: [PinnedHistoryFolder] = []
        defer {
            for folder in pinnedFolders {
                Darwin.close(folder.fd)
            }
        }

        let targets: [(url: URL, allow: (String) -> Bool)] = [
            (store.conversationsDirectory, Self.isAllowedConversationFile),
            (store.runHistoryDirectory, Self.isAllowedRunHistoryFile),
        ]

        for (dirURL, allowFile) in targets {
            guard let dirFD = try openVerifiedHistoryDirectory(dirURL) else {
                continue
            }
            let files: [String]
            do {
                files = try listRegularFiles(in: dirFD, matching: allowFile)
            } catch {
                Darwin.close(dirFD)
                throw error
            }
            pinnedFolders.append(PinnedHistoryFolder(fd: dirFD, filesToUnlink: files))
        }

        var removed = 0
        for folder in pinnedFolders {
            for name in folder.filesToUnlink {
                if Darwin.unlinkat(folder.fd, name, 0) != 0 {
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
        return removed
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
        while let entry = Darwin.readdir(stream) {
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

    private static func isAllowedRunHistoryFile(_ name: String) -> Bool {
        name == "receipts.json" || name == "receipts.quarantine" || name == ".lock" || name.hasPrefix(".pending-")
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

    private static func completionMessage(for category: RemovalCategory, removedCount: Int) -> String {
        switch category {
        case .history:
            removedCount == 0
                ? "No saved history files were found."
                : "Deleted saved history on this Mac."
        case .notes:
            removedCount == 0
                ? "No saved notes about apps were found."
                : "Deleted saved notes about apps."
        case .keys:
            removedCount == 0
                ? "No saved API keys were found."
                : "Deleted \(removedCount) saved API \(removedCount == 1 ? "key" : "keys")."
        }
    }
}
