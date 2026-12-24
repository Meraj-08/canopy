import CanopyBrainClient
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
    let conversationsDirectory: URL
    let runHistoryDirectory: URL
    let notesStore: any SecretStoring
    let notesAccount: String
    let apiKeysStore: any SecretStoring
    let apiKeyAccounts: [String]

    init(
        conversationsDirectory: URL,
        runHistoryDirectory: URL,
        notesStore: any SecretStoring,
        notesAccount: String = "app-notes-v1",
        apiKeysStore: any SecretStoring,
        apiKeyAccounts: [String] = BrainProcessManager.knownKeyEnvVars
    ) {
        self.conversationsDirectory = conversationsDirectory
        self.runHistoryDirectory = runHistoryDirectory
        self.notesStore = notesStore
        self.notesAccount = notesAccount
        self.apiKeysStore = apiKeysStore
        self.apiKeyAccounts = apiKeyAccounts
    }

    static func live() -> DataRemovalStore {
        let appSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Canopy", isDirectory: true)
        return DataRemovalStore(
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
    private let fileManager: FileManager
    private let onDeleted: @MainActor (RemovalCategory) -> Void
    private var issuedConfirmations: [UUID: RemovalCategory] = [:]

    init(
        store: DataRemovalStore = .live(),
        fileManager: FileManager = .default,
        onDeleted: @escaping @MainActor (RemovalCategory) -> Void = { _ in }
    ) {
        self.store = store
        self.fileManager = fileManager
        self.onDeleted = onDeleted
    }

    /// Starts the confirmation flow for one category (for SwiftUI `.confirmationDialog` binding).
    @discardableResult
    func requestDeletion(of category: RemovalCategory) -> RemovalConfirmation {
        lastError = nil
        let token = RemovalConfirmation(id: UUID(), category: category)
        issuedConfirmations[token.id] = category
        pendingConfirmation = token
        return token
    }

    func cancelPendingDeletion() {
        if let pending = pendingConfirmation {
            issuedConfirmations.removeValue(forKey: pending.id)
        }
        pendingConfirmation = nil
    }

    @discardableResult
    func confirmPendingDeletion() throws -> RemovalResult {
        guard let pending = pendingConfirmation else {
            throw RemovalError.confirmationExpired
        }
        return try delete(pending.category, confirmation: pending)
    }

    /// Executes deletion for `category` only when presented with a matching, unused `RemovalConfirmation`.
    @discardableResult
    func delete(_ category: RemovalCategory, confirmation: RemovalConfirmation) throws -> RemovalResult {
        guard confirmation.category == category else {
            lastError = RemovalError.confirmationMismatch.errorDescription
            throw RemovalError.confirmationMismatch
        }
        guard let expectedCategory = issuedConfirmations.removeValue(forKey: confirmation.id) else {
            lastError = RemovalError.confirmationExpired.errorDescription
            throw RemovalError.confirmationExpired
        }
        guard expectedCategory == category else {
            lastError = RemovalError.confirmationMismatch.errorDescription
            throw RemovalError.confirmationMismatch
        }
        if pendingConfirmation?.id == confirmation.id {
            pendingConfirmation = nil
        }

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

    private func deleteHistoryFiles() throws -> Int {
        var removed = 0
        for dir in [store.conversationsDirectory, store.runHistoryDirectory] {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let entries: [URL]
            do {
                entries = try fileManager.contentsOfDirectory(
                    at: dir,
                    includingPropertiesForKeys: nil,
                    options: []
                )
            } catch {
                let message = "Couldn’t read history folder. Nothing else was changed."
                lastError = message
                throw RemovalError.deleteFailed(message)
            }

            for entry in entries {
                do {
                    try fileManager.removeItem(at: entry)
                    removed += 1
                } catch {
                    let message = "Couldn’t delete all history files. Check folder permissions and try again."
                    lastError = message
                    throw RemovalError.deleteFailed(message)
                }
            }
        }
        return removed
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
