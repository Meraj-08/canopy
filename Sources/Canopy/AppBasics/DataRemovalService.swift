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
            "This deletes your saved tasks, run records and Previous History copies on this Mac. Notes, API keys, and settings are not touched. This can’t be undone."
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

/// Separate single-use confirmation bound to the exact preserved unresolved records.
/// Can only be issued internally by `DataRemovalService` from `ReceiptArchive.clear` output.
struct UnresolvedHistoryConfirmation: Identifiable, Equatable, Sendable {
    let id: UUID
    let expectedEffects: [UnresolvedEffectRecord]

    var preservedCount: Int { expectedEffects.count }

    fileprivate init(id: UUID = UUID(), expectedEffects: [UnresolvedEffectRecord]) {
        self.id = id
        self.expectedEffects = expectedEffects
    }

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
    let skippedItems: Int
    let preservedUnresolvedCount: Int
    let hasQuarantinedRecords: Bool
    let message: String

    var isPartial: Bool {
        skippedItems > 0
    }

    var needsUnresolvedConfirmation: Bool {
        preservedUnresolvedCount > 0
    }

    init(
        category: RemovalCategory,
        removedItems: Int,
        skippedItems: Int = 0,
        preservedUnresolvedCount: Int = 0,
        hasQuarantinedRecords: Bool = false,
        message: String
    ) {
        self.category = category
        self.removedItems = removedItems
        self.skippedItems = skippedItems
        self.preservedUnresolvedCount = preservedUnresolvedCount
        self.hasQuarantinedRecords = hasQuarantinedRecords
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
        apiKeyAccounts: [String] = BrainProcessManager.knownKeyEnvVars + [ModelReplyAccount.deepseek.rawValue]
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
    private let notificationCenter: NotificationCenter
    private let onDeleted: @MainActor (RemovalCategory) -> Void
    private let readDirectoryEntry: DirectoryEntryReader
    private var activeConfirmation: RemovalConfirmation?
    private var activeUnresolvedConfirmation: UnresolvedHistoryConfirmation?

    init(
        store: DataRemovalStore = .live(),
        notificationCenter: NotificationCenter = .default,
        onDeleted: @escaping @MainActor (RemovalCategory) -> Void = { _ in },
        readDirectoryEntry: @escaping DirectoryEntryReader = { Darwin.readdir($0) }
    ) {
        self.store = store
        self.notificationCenter = notificationCenter
        self.onDeleted = onDeleted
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
    /// preserving any unresolved effects behind a separate confirmation bound to those record IDs.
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
            result = try deleteInitialHistory()
        case .notes:
            let count = try deleteNotesItem()
            result = RemovalResult(
                category: .notes,
                removedItems: count,
                message: Self.notesCompletionMessage(removedCount: count)
            )
        case .keys:
            let count = try deleteAPIKeyItems()
            result = RemovalResult(
                category: .keys,
                removedItems: count,
                message: Self.keysCompletionMessage(removedCount: count)
            )
        }

        lastResult = result
        onDeleted(category)
        return result
    }

    /// Clears only the preserved unresolved run-history record IDs covered by `confirmation`
    /// under `ReceiptArchive`'s lock. Does not touch `Conversations/`, receipts, or newer effects.
    @discardableResult
    func deleteUnresolvedHistory(confirmation: UnresolvedHistoryConfirmation) throws -> RemovalResult {
        guard let active = activeUnresolvedConfirmation, active == confirmation else {
            lastError = RemovalError.confirmationExpired.errorDescription
            throw RemovalError.confirmationExpired
        }
        activeUnresolvedConfirmation = nil
        pendingUnresolvedHistoryConfirmation = nil
        lastError = nil

        let runHistoryFD = try openVerifiedHistoryDirectory(store.runHistoryDirectory)
        if let runHistoryFD { Darwin.close(runHistoryFD) }

        let archive = makeRunHistoryArchive()
        let removedEffects: Int
        do {
            removedEffects = try archive.removeUnresolved(matching: confirmation.expectedEffects)
        } catch {
            let message = "Couldn’t clear unresolved run history. Nothing was changed."
            lastError = message
            throw RemovalError.deleteFailed(message)
        }

        let quarantined = hasQuarantinedRunHistory()
        let result = RemovalResult(
            category: .history,
            removedItems: removedEffects,
            preservedUnresolvedCount: 0,
            hasQuarantinedRecords: quarantined,
            message: Self.unresolvedClearedMessage(
                removed: removedEffects,
                expected: confirmation.preservedCount,
                hasQuarantinedRecords: quarantined
            )
        )
        lastResult = result
        onDeleted(.history)
        return result
    }

    private func makeRunHistoryArchive() -> ReceiptArchive {
        store.usesDefaultRunHistoryArchive
            ? ReceiptArchive()
            : ReceiptArchive(directory: store.runHistoryDirectory)
    }

    private struct ConversationScanResult {
        let regularFiles: [String]
        let skippedUnsafeFiles: Int
    }

    private func deleteInitialHistory() throws -> RemovalResult {
        // Preflight-open and validate both directories before deleting anything so
        // an invalid, symlinked, wrong-type, or unreadable path fails with nothing changed.
        let conversationsFD = try openVerifiedHistoryDirectory(store.conversationsDirectory)
        defer { if let conversationsFD { Darwin.close(conversationsFD) } }

        let runHistoryFD = try openVerifiedHistoryDirectory(store.runHistoryDirectory)
        if let runHistoryFD { Darwin.close(runHistoryFD) }

        let archive = makeRunHistoryArchive()
        do {
            return try archive.withOwnership {
                if try archive.hasPendingClear() {
                    let message = "Canopy couldn’t finish clearing history. Open History to try again or start fresh."
                    lastError = message
                    throw RemovalError.deleteFailed(message)
                }
                return try deleteOwnedHistory(conversationsFD: conversationsFD, archive: archive)
            }
        } catch let error as RemovalError {
            throw error
        } catch ReceiptArchive.Failure.busy {
            let message = "Another copy of Canopy is using your history. Quit that copy and try again."
            lastError = message
            throw RemovalError.deleteFailed(message)
        } catch {
            let message = "Canopy can’t open your history. Check folder permissions and try again."
            lastError = message
            throw RemovalError.deleteFailed(message)
        }
    }

    private func deleteOwnedHistory(conversationsFD: Int32?, archive: ReceiptArchive) throws -> RemovalResult {
        let scan: ConversationScanResult
        if let conversationsFD {
            scan = try listConversationFiles(in: conversationsFD)
        } else {
            scan = ConversationScanResult(regularFiles: [], skippedUnsafeFiles: 0)
        }

        try BrainHistory.clear(beside: store.conversationsDirectory)
        var conversationRemoved = 0
        if let conversationsFD {
            for name in scan.regularFiles {
                if Darwin.unlinkat(conversationsFD, name, 0) != 0 {
                    if errno == ENOENT { continue }
                    let message = conversationRemoved == 0
                        ? "Couldn’t delete history files. Check folder permissions and try again. Nothing was changed."
                        : "Deleted \(conversationRemoved) conversation \(conversationRemoved == 1 ? "file" : "files"), but couldn’t finish removing all of them. Check folder permissions and try again."
                    lastError = message
                    throw RemovalError.deleteFailed(message)
                }
                conversationRemoved += 1
            }
        }

        let report: ReceiptArchive.HistoryClearReport
        do {
            report = try archive.clear(acknowledgeUnresolved: false)
        } catch {
            let message = conversationRemoved == 0
                ? "Couldn’t clear run history. Nothing was changed."
                : "Deleted \(conversationRemoved) conversation \(conversationRemoved == 1 ? "file" : "files"), but couldn’t clear run history. Check folder permissions and try again."
            lastError = message
            throw RemovalError.deleteFailed(message)
        }

        // Always drop pre-clear queued receipts in ActivityRecorder, even when 0 receipts were stored.
        notificationCenter.post(name: .runHistoryCleared, object: nil)

        let keptEffects = report.preservedEffects
        if !keptEffects.isEmpty {
            let token = UnresolvedHistoryConfirmation(expectedEffects: keptEffects)
            activeUnresolvedConfirmation = token
            pendingUnresolvedHistoryConfirmation = token
        }

        let copiesRemoved: Int
        do {
            copiesRemoved = try archive.removePreviousHistory()
        } catch {
            onDeleted(.history)
            let message = "Cleared current run records, but couldn’t remove all recovery copies. Check Previous History and try again."
            lastError = message
            throw RemovalError.deleteFailed(message)
        }
        let totalRemoved = conversationRemoved + report.removedReceipts + copiesRemoved
        let quarantined = hasQuarantinedRunHistory()
        return RemovalResult(
            category: .history,
            removedItems: totalRemoved,
            skippedItems: scan.skippedUnsafeFiles,
            preservedUnresolvedCount: keptEffects.count,
            hasQuarantinedRecords: quarantined,
            message: Self.historyCompletionMessage(
                conversationFilesRemoved: conversationRemoved,
                receiptsRemoved: report.removedReceipts,
                copiesRemoved: copiesRemoved,
                skippedUnsafeFiles: scan.skippedUnsafeFiles,
                keptUnresolved: keptEffects.count,
                hasQuarantinedRecords: quarantined
            )
        )
    }

    private func hasQuarantinedRunHistory() -> Bool {
        guard let dirFD = try? openVerifiedHistoryDirectory(store.runHistoryDirectory) else {
            return false
        }
        defer { Darwin.close(dirFD) }
        var info = stat()
        return Darwin.fstatat(dirFD, "receipts.quarantine", &info, AT_SYMLINK_NOFOLLOW) == 0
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

    private func listConversationFiles(in dirFD: Int32) throws -> ConversationScanResult {
        let scanFD = Darwin.dup(dirFD)
        guard scanFD >= 0, let stream = Darwin.fdopendir(scanFD) else {
            if scanFD >= 0 { Darwin.close(scanFD) }
            let message = "Couldn’t read Canopy’s history folder. Nothing was changed."
            lastError = message
            throw RemovalError.deleteFailed(message)
        }
        defer { Darwin.closedir(stream) }

        var regularFiles: [String] = []
        var skippedUnsafeFiles = 0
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
            guard Self.isAllowedConversationFile(name) else { continue }
            var info = stat()
            guard Darwin.fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                if errno == ENOENT { continue }
                let message = "Couldn’t inspect history files safely. Nothing was changed."
                lastError = message
                throw RemovalError.deleteFailed(message)
            }
            guard (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == Darwin.geteuid() else {
                skippedUnsafeFiles += 1
                continue
            }
            regularFiles.append(name)
        }
        return ConversationScanResult(regularFiles: regularFiles, skippedUnsafeFiles: skippedUnsafeFiles)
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

    // The user may configure a server after the removal service was created.
    var compatibleServer: () -> CompatibleServer? = { nil }

    private func deleteAPIKeyItems() throws -> Int {
        var removed = 0
        var accounts = store.apiKeyAccounts
        if let server = compatibleServer() { accounts.append(server.keychainAccount) }
        let configured = Set(store.apiKeysStore.configuredAccounts(accounts))
        for account in accounts {
            do {
                let existed = configured.contains(account)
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

    // MARK: Plan folders

    /// Removes a plan's folder, or only `items` inside it, and returns how many entries went.
    /// Holds the same lock as the helper, so a running task or check is never cut off halfway.
    /// Links are removed but never followed. Blocks for up to `timeout`, so call it off the main actor.
    nonisolated static func removePlanFolder(
        _ plan: ModelAccountCheck, items: [String]? = nil, root: URL? = nil, timeout: Duration = .seconds(5)
    ) throws -> Int {
        let failed = RemovalError.deleteFailed("Couldn’t remove \(plan.toolName)’s files safely. Check folder permissions and try again.")
        let path = try root.map { ($0.deletingLastPathComponent().resolvingSymlinksInPath(), [$0.lastPathComponent]) } ?? {
            let name = ProcessInfo.processInfo.environment["CANOPY_DATA_ROOT_NAME"] ?? "Canopy"
            guard ["Canopy", "Canopy Plan Test", "Canopy Typing Test"].contains(name) else { throw failed }
            return (FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath(),
                    ["Library", "Application Support", name])
        }()
        var parent = Darwin.open(path.0.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw failed }
        defer { Darwin.close(parent) }
        for component in path.1 {
            guard let next = try openOwnFolder(component, in: parent, or: failed) else { return 0 }
            Darwin.close(parent)
            parent = next
        }
        guard let folder = try openOwnFolder(plan.folderName, in: parent, or: failed) else { return 0 }
        defer { Darwin.close(folder) }

        let lock = try lockPlanFolder(folder, plan, timeout: timeout, or: failed)
        defer { Darwin.close(lock) }
        if let items {
            return try items.reduce(0) { try $0 + removeTree($1, in: folder, or: failed) }
        }
        var removed = 0
        // The lock goes last, so nobody can take a new one while a sign-in is still here.
        for name in try names(in: folder, or: failed) where name != ".lock" {
            removed += try removeTree(name, in: folder, or: failed)
        }
        removed += try removeTree(".lock", in: folder, or: failed)
        guard Darwin.unlinkat(parent, plan.folderName, AT_REMOVEDIR) == 0 else { throw failed }
        return removed + 1
    }

    /// Nil when it does not exist. A link, a file or another user's folder is an error.
    nonisolated private static func openOwnFolder(_ name: String, in parent: Int32, or failed: RemovalError) throws -> Int32? {
        let folder = Darwin.openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if folder < 0 {
            if errno == ENOENT { return nil }
            throw failed
        }
        var info = stat()
        guard Darwin.fstat(folder, &info) == 0, info.st_uid == Darwin.geteuid() else {
            Darwin.close(folder)
            throw failed
        }
        return folder
    }

    nonisolated private static func lockPlanFolder(
        _ folder: Int32, _ plan: ModelAccountCheck, timeout: Duration, or failed: RemovalError
    ) throws -> Int32 {
        let deadline = ContinuousClock.now + timeout
        while true {
            let lock = Darwin.openat(folder, ".lock", O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if lock < 0 {
                // macOS reports this when the helper creates the file at the same moment. A folder
                // that went away looks the same, so stop at the deadline.
                guard errno == ENOENT, ContinuousClock.now < deadline else { throw failed }
                usleep(20_000)
                continue
            }
            var held = stat(), current = stat()
            guard Darwin.fstat(lock, &held) == 0, held.st_uid == Darwin.geteuid(), (held.st_mode & S_IFMT) == S_IFREG else {
                Darwin.close(lock)
                throw failed
            }
            // The helper may have removed the file this lock is on, so compare it with the one there now.
            if flock(lock, LOCK_EX | LOCK_NB) == 0, Darwin.fstatat(folder, ".lock", &current, AT_SYMLINK_NOFOLLOW) == 0,
               held.st_ino == current.st_ino, held.st_dev == current.st_dev {
                return lock
            }
            Darwin.close(lock)
            guard ContinuousClock.now < deadline else {
                throw RemovalError.deleteFailed("\(plan.toolName) is still busy. Wait a moment and try again.")
            }
            usleep(20_000)
        }
    }

    nonisolated private static func names(in folder: Int32, or failed: RemovalError) throws -> [String] {
        let copy = Darwin.openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0, let stream = Darwin.fdopendir(copy) else {
            if copy >= 0 { Darwin.close(copy) }
            throw failed
        }
        defer { Darwin.closedir(stream) }
        var names: [String] = []
        while true {
            errno = 0
            guard let entry = Darwin.readdir(stream) else {
                if errno != 0 { throw failed }
                return names
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if name != ".", name != ".." { names.append(name) }
        }
    }

    nonisolated private static func removeTree(_ name: String, in parent: Int32, or failed: RemovalError) throws -> Int {
        var info = stat()
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw failed }
        guard Darwin.fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return 0 }
            throw failed
        }
        guard info.st_uid == Darwin.geteuid() else { throw failed }
        guard (info.st_mode & S_IFMT) == S_IFDIR else {
            guard Darwin.unlinkat(parent, name, 0) == 0 || errno == ENOENT else { throw failed }
            return 1
        }
        guard let folder = try openOwnFolder(name, in: parent, or: failed) else { return 0 }
        defer { Darwin.close(folder) }
        var removed = 0
        for child in try names(in: folder, or: failed) { removed += try removeTree(child, in: folder, or: failed) }
        guard Darwin.unlinkat(parent, name, AT_REMOVEDIR) == 0 else { throw failed }
        return removed + 1
    }

    private static func quarantineSuffix(_ hasQuarantinedRecords: Bool) -> String {
        hasQuarantinedRecords
            ? " Unreadable old records are still in Canopy’s RunHistory folder."
            : ""
    }

    private static func unresolvedClearedMessage(
        removed: Int,
        expected: Int,
        hasQuarantinedRecords: Bool
    ) -> String {
        let base: String
        if removed == expected {
            base = removed == 1
                ? "Removed 1 unresolved history record."
                : "Removed \(removed) unresolved history records."
        } else if removed == 0 {
            base = expected == 1
                ? "None of the 1 unresolved history record remained to remove."
                : "None of the \(expected) unresolved history records remained to remove."
        } else {
            base = "Removed \(removed) of \(expected) unresolved history records (the rest were already settled or removed)."
        }
        return base + quarantineSuffix(hasQuarantinedRecords)
    }

    private static func historyCompletionMessage(
        conversationFilesRemoved: Int,
        receiptsRemoved: Int,
        copiesRemoved: Int,
        skippedUnsafeFiles: Int,
        keptUnresolved: Int,
        hasQuarantinedRecords: Bool
    ) -> String {
        let totalRemoved = conversationFilesRemoved + receiptsRemoved + copiesRemoved
        let convWord = conversationFilesRemoved == 1 ? "file" : "files"
        let receiptWord = receiptsRemoved == 1 ? "record" : "records"
        var countsSummary = "\(conversationFilesRemoved) conversation \(convWord), \(receiptsRemoved) run \(receiptWord)"

        if copiesRemoved > 0 {
            countsSummary += ", \(copiesRemoved) recovery \(copiesRemoved == 1 ? "copy" : "copies")"
        }
        var parts: [String] = []
        if skippedUnsafeFiles > 0 {
            let itemWord = skippedUnsafeFiles == 1 ? "item was" : "items were"
            if totalRemoved > 0 {
                parts.append("Partly deleted history (\(countsSummary)), but \(skippedUnsafeFiles) \(itemWord) not deleted (wrong owner or not a regular file).")
            } else {
                parts.append("Partly deleted history: 0 removed; \(skippedUnsafeFiles) \(itemWord) not deleted (wrong owner or not a regular file).")
            }
        } else if totalRemoved > 0 {
            parts.append("Deleted saved history (\(countsSummary)).")
        }

        if keptUnresolved > 0 {
            let recordWord = keptUnresolved == 1 ? "record" : "records"
            let stepWord = keptUnresolved == 1 ? "a step" : "steps"
            parts.append("Kept \(keptUnresolved) \(recordWord) of \(stepWord) that may have changed something.")
        }

        if parts.isEmpty {
            if hasQuarantinedRecords {
                parts.append("No active history files were found.")
            } else {
                return "No saved history files were found."
            }
        }

        return parts.joined(separator: " ") + quarantineSuffix(hasQuarantinedRecords)
    }

    private static func notesCompletionMessage(removedCount: Int) -> String {
        removedCount == 0
            ? "No saved notes about apps were found."
            : "Deleted saved notes about apps."
    }

    private static func keysCompletionMessage(removedCount: Int) -> String {
        removedCount == 0
            ? "No saved API keys were found."
            : "Deleted \(removedCount) saved API \(removedCount == 1 ? "key" : "keys")."
    }
}
