import CanopyEngine
import Combine
import CryptoKit
import CanopyBrainClient
import Foundation

struct Conversation: Codable, Equatable, Identifiable {
    let id: UUID
    var title: String
    let createdAt: Date
    var updatedAt: Date
    var entries: [ConversationEntry]
}

struct ConversationEntry: Codable, Equatable, Identifiable {
    enum Status: String, Codable {
        case running, completed, preview, refused, blocked, failed, stopped, interrupted, uncertain
    }

    let id: UUID
    fileprivate let requestID: UUID
    let goal: String
    var memorySource: ConversationMemorySource?
    let createdAt: Date
    var updatedAt: Date
    var reply: String?
    var status: Status
    let target: String?
    let mode: String
    var receiptID: String?
    /// An unresolved terminal result can arrive without a corresponding step.
    var unresolvedResultAt: Date?
    var steps: [ConversationStep]

    /// History and memory must agree when step evidence contradicts a terminal result.
    var statusWithStepEvidence: Status {
        guard status != .running else { return .running }
        if steps.contains(where: {
            $0.verification == .pending || $0.verification == .uncertain ||
                (status == .completed && $0.verification != .verified)
        }) { return .uncertain }
        return status
    }
}

struct ConversationStep: Codable, Equatable, Identifiable {
    enum Verification: String, Codable {
        case pending, refused, verified, uncertain
    }

    let id: String
    let summary: String
    var verification: Verification
    let timestamp: Date
    var taskProgress: TaskProgressNote.Progress?

    init(id: String, summary: String, verification: Verification, timestamp: Date = Date()) {
        self.id = id
        self.summary = summary
        self.verification = verification
        self.timestamp = timestamp
    }
}

/// Local UI history. Callers supply only user-facing goal/reply text and
/// content-minimized outcome summaries. The store has no execution or network API.
@MainActor
final class ConversationStore: ObservableObject {
    private struct History: Codable {
        var version = 1
        var conversations: [Conversation] = []
        var selectedID: UUID?
    }

    static let conversationLimit = 30
    static let entryLimit = 100
    private static let stepLimit = 24
    private static let requestLimit = 512

    @Published private var saved = History()
    @Published private var transient = History()
    @Published private(set) var isPrivate = false
    enum LoadState { case loading, empty, readable, unreadable }
    enum StorageFailure: String {
        case inUse = "Another copy of Canopy is using your history. Tasks here won’t be saved."
        case changed = "History changed. Reload it before making changes."
        case open = "Saved history couldn’t be opened. Clear history to start again."
        case save = "Couldn’t save conversation history."
        case delete = "Couldn’t delete this task."
        case clear = "Couldn’t clear saved history."
        case recovery = "Canopy couldn’t finish clearing history. Check the saved files and try again."
    }
    @Published private(set) var failure: StorageFailure?
    var storageError: String? { failure?.rawValue }
    var loadState: LoadState {
        if loading { return .loading }
        if unreadable { return .unreadable }
        return saved.conversations.isEmpty ? .empty : .readable
    }
    let didFinishTask = PassthroughSubject<Void, Never>()
    // Recovery can replace the selected chat without explicit navigation.
    // Invalidate chat-scoped opt-ins without discarding an unsent draft.
    let didReplaceSelectionOnReload = PassthroughSubject<Void, Never>()
    private var loading = true
    private let recoveryArchive: ReceiptArchive?

    /// Explicit navigation and privacy changes invalidate the controller's draft context.
    var onSelectionChange: (() -> Void)?
    var beforePrivateMode: (() -> Void)?
    var canChangeSelection: () -> Bool = { true }

    private let file: ConversationHistoryFile?
    private let now: () -> Date
    private var active = Set<UUID>()
    private var recentRequests: [UUID] = []
    private var unreadable = false

    private var history: History { isPrivate ? transient : saved }
    var conversations: [Conversation] { history.conversations }
    /// Both History views use this list. The active workspace can still show the current private transcript.
    var historyTasks: [Conversation] { isPrivate ? [] : saved.conversations }
    var selectedID: UUID? { history.selectedID }
    var selectedConversation: Conversation? { conversations.first { $0.id == selectedID } }

    /// Oldest first within the current saved selection. Read at point of use:
    /// navigation, private mode, deletion and recovery all invalidate context.
    var selectedMemory: [ConversationMemory] { selectedMemorySnapshot ?? [] }

    /// A search must distinguish an unavailable history from a valid empty selection.
    var selectedMemorySnapshot: [ConversationMemory]? {
        guard !isPrivate, ownsHistory, loadState == .readable || loadState == .empty,
              failure == nil, !unsavedFinish else { return nil }
        do {
            guard try recoveryArchive?.hasPendingClear() != true,
                  try matchingRevision() != nil else { return nil }
        } catch { return nil }
        guard let conversation = selectedConversation else { return [] }
        return conversation.entries.compactMap { ConversationMemory(conversationID: conversation.id, entry: $0) }
    }

    /// Only for an explicit user edit of a reviewed fact. Passing nil forgets
    /// the memory. The original history and task outcome remain unchanged.
    func updateMemory(_ expected: ConversationMemory, fact: String?, revision: Data) -> Bool {
        guard active.isEmpty, canChangeSelection(), expected.fact != nil,
              selectedMemory.contains(expected), (try? taskRevision()) == revision,
              let chat = saved.conversations.firstIndex(where: { $0.id == expected.conversationID }),
              let entry = saved.conversations[chat].entries.firstIndex(where: { $0.id == expected.entryID })
        else { return false }
        if let fact, !ConversationMemory.validCorrection(fact) { return false }
        var next = saved
        next.conversations[chat].entries[entry].memorySource = fact.map { ConversationMemorySource(correction: $0) }
        return commit(next)
    }

    private var ownership: ReceiptArchive.Ownership?
    private var loadedRevision: Data?
    private var pendingResults = Set<UUID>()
    private var reopenedEntries: Set<UUID>?
    var reopenedEntryIDs: Set<UUID> { reopenedEntries ?? [] }
    var restartRecoveryTime: Date { now() }
    var unsavedFinish: Bool { !pendingResults.isEmpty }
    var ownsHistory: Bool { file == nil || ownership != nil }
    /// Last known storage state only. A status question must not open or inspect history.
    var persistentHistoryAvailable: Bool {
        file != nil && !isPrivate && ownsHistory && !loading && !unreadable && failure == nil && !unsavedFinish
    }
    var recoveryFolder: URL? { recoveryArchive?.directoryURL }

    init(fileURL: URL? = nil, inMemory: Bool = false, archive: ReceiptArchive? = nil,
         now: @escaping () -> Date = { Date() }) {
        self.now = now
        file = inMemory ? nil : ConversationHistoryFile(url: fileURL ?? ConversationHistoryFile.defaultURL)
        if inMemory { recoveryArchive = nil }
        else if let archive { recoveryArchive = archive }
        else if let fileURL {
            let folder = fileURL.deletingLastPathComponent()
            let run = folder.deletingLastPathComponent().appendingPathComponent("RunHistory")
            recoveryArchive = ReceiptArchive(directory: folder.lastPathComponent == "Conversations" ? run : folder)
        } else { recoveryArchive = ReceiptArchive() }
        reload()
    }

    /// Release at shutdown. Any later use requires a full reload under a new lease.
    func close() {
        ownership = nil
        loadedRevision = nil
        active.removeAll()
        saved = History()
        pendingResults.removeAll()
        unreadable = true
        failure = .inUse
    }

    private static func revision(_ data: Data?) -> Data {
        Data(SHA256.hash(data: data ?? Data()))
    }

    // SwiftUI can read memory during rendering. Validate the file without
    // publishing a storage error from a computed property.
    private func matchingRevision() throws -> Data? {
        guard ownsHistory else { throw ReceiptArchive.Failure.busy }
        let actual = Self.revision(try file?.read())
        return file == nil || actual == loadedRevision ? actual : nil
    }

    func taskRevision() throws -> Data {
        guard let actual = try matchingRevision() else {
            failure = .changed
            throw ReceiptArchive.Failure.busy
        }
        return actual
    }

    func startFresh() throws {
        guard ownsHistory, failure == .recovery, !isPrivate, active.isEmpty, canChangeSelection(),
              let file, let recoveryArchive else { throw ReceiptArchive.Failure.busy }
        let pending = unsavedFinish ? try JSONEncoder().encode(saved) : nil
        try recoveryArchive.startFresh(tasks: file.read(), unsaved: pending) {
            try file.write(JSONEncoder().encode(History()))
        }
        pendingResults.removeAll()
        reload()
        onSelectionChange?()
    }

    func requireClearRecovery() {
        unreadable = true
        failure = .recovery
    }

    enum ResultDestination { case currentHistory, previousHistory }

    /// Reports where pending results were written, independently of the subsequent read.
    @discardableResult
    func reload() -> ResultDestination? {
        var destination: ResultDestination?
        guard !isPrivate, active.isEmpty, canChangeSelection() else { return destination }
        let previousSelection = selectedID
        loading = true
        defer {
            loading = false
            if selectedID != previousSelection { didReplaceSelectionOnReload.send() }
        }
        if let archive = recoveryArchive, ownership == nil {
            do { ownership = try archive.claimOwnership() }
            catch {
                unreadable = true
                failure = error as? ReceiptArchive.Failure == .busy ? .inUse : .open
                return destination
            }
        }
        do {
            if let file {
                try recoveryArchive?.recoverHistory(taskRevision: {
                    try file.read().map { Self.revision($0) }
                }, removingTasks: { try file.remove() })
            }
        } catch {
            requireClearRecovery()
            return destination
        }
        do {
            unreadable = false
            if unsavedFinish {
                if let file, let recoveryArchive, Self.revision(try file.read()) != loadedRevision {
                    // Only retain pending outcomes. The stale snapshot may include
                    // tasks that were deliberately removed by the newer writer.
                    let results = saved.conversations.flatMap(\.entries).filter { pendingResults.contains($0.id) }
                    do {
                        try recoveryArchive.preserveUnsavedResults(JSONEncoder().encode(results))
                    } catch {
                        failure = .changed
                        return destination
                    }
                    pendingResults.removeAll()
                    destination = .previousHistory
                } else {
                    guard save(saved) else { return destination }
                    destination = .currentHistory
                }
            }
            failure = nil
            let bytes = try file?.read()
            loadedRevision = Self.revision(bytes)
            var loaded = try bytes.map { try JSONDecoder().decode(History.self, from: $0) } ?? History()
            guard loaded.version == 1 else { throw ConversationHistoryFile.Failure.invalidFile }
            for index in loaded.conversations.indices {
                ConversationMemory.validateSources(in: &loaded.conversations[index])
            }
            // An empty successful load also establishes this process's starting point.
            if file != nil, reopenedEntries == nil {
                reopenedEntries = Set(loaded.conversations.flatMap(\.entries).map(\.id))
            }
            saved = loaded
            var recovered = loaded
            if interruptRunning(in: &recovered) {
                if !save(recovered) {
                    for entry in loaded.conversations.flatMap(\.entries) where entry.status == .running {
                        pendingResults.insert(entry.id)
                    }
                }
                saved = recovered
            }
        } catch {
            unreadable = true
            failure = .open
        }
        return destination
    }

    @discardableResult
    func newConversation() -> UUID {
        var next = history
        let conversation = makeConversation()
        guard canChangeSelection() else { return next.selectedID ?? conversation.id }
        next.conversations.insert(conversation, at: 0)
        next.selectedID = conversation.id
        if commit(next) { onSelectionChange?() }
        return conversation.id
    }

    func select(_ id: UUID) {
        guard canChangeSelection() else { return }
        var next = history
        guard next.selectedID != id, next.conversations.contains(where: { $0.id == id }) else { return }
        next.selectedID = id
        if commit(next) { onSelectionChange?() }
    }

    func search(_ query: String) -> [Conversation] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return conversations }
        return conversations.filter { conversation in
            conversation.title.localizedStandardContains(term) || conversation.entries.contains { entry in
                entry.goal.localizedStandardContains(term) ||
                    entry.reply?.localizedStandardContains(term) == true ||
                    entry.target?.localizedStandardContains(term) == true ||
                    entry.receiptID?.localizedStandardContains(term) == true ||
                    entry.taskNote?.summary.localizedStandardContains(term) == true ||
                    entry.steps.contains { $0.summary.localizedStandardContains(term) }
            }
        }
    }

    func rename(_ id: UUID, to title: String) {
        let cleaned = Self.text(title, limit: 160)
        var next = history
        guard !cleaned.isEmpty, let index = next.conversations.firstIndex(where: { $0.id == id }) else { return }
        next.conversations[index].title = cleaned
        _ = commit(next)
    }

    func delete(_ id: UUID) {
        guard canChangeSelection() else { return }
        var next = history
        guard let index = next.conversations.firstIndex(where: { $0.id == id }) else { return }
        let removed = next.conversations.remove(at: index)
        let removedSelection = next.selectedID == id
        if removedSelection { next.selectedID = next.conversations.first?.id }
        if commit(next, failure: .delete) {
            active.subtract(removed.entries.map(\.id))
            if removedSelection { onSelectionChange?() }
        }
    }

    @discardableResult
    func clear() -> Bool {
        guard canChangeSelection(), active.isEmpty, isPrivate || (ownsHistory && failure != .recovery) else { return false }
        if isPrivate {
            transient = History()
        } else {
            do {
                _ = try taskRevision()
                if let file { try BrainHistory.clear(beside: file.url.deletingLastPathComponent()) }
                try file?.remove()
                loadedRevision = Self.revision(nil)
                pendingResults.removeAll()
                saved = History()
                unreadable = false
                failure = nil
            } catch {
                if failure != .changed { failure = .clear }
                return false
            }
        }
        active.removeAll()
        onSelectionChange?()
        return true
    }

    /// Settings removed the saved file. Leave the private session and its draft alone.
    func savedHistoryWasDeleted() {
        guard ownsHistory, isPrivate || (active.isEmpty && canChangeSelection()) else { return }
        do {
            guard try file?.read() == nil else { return }
            loadedRevision = Self.revision(nil)
            pendingResults.removeAll()
            saved = History()
            unreadable = false
            failure = nil
            if !isPrivate { onSelectionChange?() }
        } catch {
            unreadable = true
            failure = .open
        }
    }

    func setPrivate(_ enabled: Bool) {
        guard enabled != isPrivate else { return }
        if enabled { beforePrivateMode?() }
        guard canChangeSelection() else { return }
        if enabled {
            var next = saved
            if interruptRunning(in: &next) {
                _ = save(next)
                saved = next
            }
        }
        active.removeAll()
        transient = History()
        isPrivate = enabled
        onSelectionChange?()
    }

    /// This text is for a new draft the user can edit and submit explicitly.
    func reviewForReuse(entryID: UUID, includeReply: Bool = false) -> String? {
        guard let entry = conversations.lazy.flatMap(\.entries).first(where: { $0.id == entryID }),
              entry.status != .running else { return nil }
        guard includeReply, let reply = entry.reply else { return entry.goal }
        return "Previous request\n\(entry.goal)\n\nPrevious written reply\n\(reply)\n\nFollow-up\n"
    }

    @discardableResult
    func begin(goal: String, target: String? = nil, mode: String, requestID: UUID = UUID(),
               excludeFromMemory: Bool = false) -> UUID? {
        let bounded = Self.text(goal, limit: 4_096)
        let cleaned = ConversationMemory.needsRedaction(bounded) ? "[redacted]" : bounded
        var next = history
        guard !cleaned.isEmpty, !recentRequests.contains(requestID),
              !saved.conversations.contains(where: { $0.entries.contains { $0.requestID == requestID } }),
              !transient.conversations.contains(where: { $0.entries.contains { $0.requestID == requestID } })
        else { return nil }
        if next.selectedID == nil {
            let conversation = makeConversation()
            next.conversations.insert(conversation, at: 0)
            next.selectedID = conversation.id
        }
        guard let index = next.conversations.firstIndex(where: { $0.id == next.selectedID }) else { return nil }
        let time = now()
        let id = UUID()
        var conversation = next.conversations.remove(at: index)
        if conversation.entries.isEmpty && conversation.title == "New conversation" {
            conversation.title = Self.text(cleaned.components(separatedBy: .newlines)[0], limit: 80)
        }
        conversation.updatedAt = time
        conversation.entries.append(ConversationEntry(
            id: id, requestID: requestID, goal: cleaned,
            memorySource: !isPrivate && !excludeFromMemory && cleaned == goal && ConversationMemory.allows(cleaned)
                ? ConversationMemorySource() : nil,
            createdAt: time, updatedAt: time,
            reply: nil, status: .running, target: target.map { Self.text($0, limit: 256) },
            mode: Self.text(mode, limit: 80), receiptID: nil, steps: []
        ))
        next.conversations.insert(conversation, at: 0)
        guard commit(next) else { return nil }
        active.insert(id)
        recentRequests.append(requestID)
        if recentRequests.count > Self.requestLimit { recentRequests.removeFirst() }
        return id
    }

    func recordReply(_ reply: String, for id: UUID) {
        let cleaned = Self.text(reply, limit: 8_192)
        guard !cleaned.isEmpty else { return }
        _ = update(id) { entry in
            guard entry.reply == nil else { return false }
            entry.reply = cleaned
            return true
        }
    }

    func recordStep(_ step: ConversationStep, for id: UUID,
                    operation: TaskProgressNote.Operation? = nil,
                    mailArchiveCounts: TaskProgressNote.ArchiveCounts? = nil) {
        let key = Self.text(step.id, limit: 128)
        let summary = Self.text(step.summary, limit: 384)
        guard !key.isEmpty, !summary.isEmpty else { return }
        _ = update(id) { entry in
            var cleaned = ConversationStep(
                id: key, summary: summary, verification: step.verification,
                timestamp: mailArchiveCounts == nil ? step.timestamp : now()
            )
            if !isPrivate, let operation {
                cleaned.taskProgress = .init(operation: operation)
                if entry.target == "com.apple.mail", entry.mode == BrainExecutionMode.drive.rawValue {
                    cleaned.taskProgress?.mailArchiveCounts = mailArchiveCounts
                }
            }
            if let index = entry.steps.firstIndex(where: { $0.id == key }) {
                let previous = entry.steps[index].verification
                guard previous == .pending && step.verification != .pending ||
                        previous == .uncertain && step.verification == .verified else { return false }
                cleaned.taskProgress?.review = entry.steps[index].taskProgress?.review
                entry.steps[index] = cleaned
            } else {
                guard entry.steps.count < Self.stepLimit else { return false }
                entry.steps.append(cleaned)
            }
            return true
        }
    }

    func recordReview(_ decision: TaskProgressNote.Review.Decision, stepID: String, for id: UUID) {
        guard !isPrivate else { return }
        let key = Self.text(stepID, limit: 128)
        _ = update(id) { entry in
            guard let index = entry.steps.firstIndex(where: { $0.id == key }),
                  entry.steps[index].verification == .pending,
                  let progress = entry.steps[index].taskProgress, progress.review == nil else { return false }
            entry.steps[index].taskProgress?.review = .init(decision: decision, timestamp: now())
            return true
        }
    }

    /// An observation is a local audit activity, independent of the task outcome.
    /// Use the existing History entry and step format so normal deletion covers it.
    func recordPairedObservation(task: UUID, agentLabel: String, view: PairedObservationView) -> Bool {
        guard !isPrivate, file != nil, !unreadable else { return false }
        var next = saved
        let time = now()
        let shared = view == .task ? "task steps and results" : "a shared window description"
        let step = ConversationStep(id: UUID().uuidString,
                                    summary: "\(agentLabel) was allowed to read \(shared)",
                                    verification: .verified, timestamp: time)
        if let index = next.conversations.firstIndex(where: { $0.id == task }),
           next.conversations[index].entries.count == 1,
           next.conversations[index].entries[0].requestID == task {
            guard next.conversations[index].entries[0].steps.count < Self.stepLimit else { return false }
            next.conversations[index].entries[0].steps.append(step)
            next.conversations[index].entries[0].updatedAt = time
            next.conversations[index].updatedAt = time
        } else {
            guard !next.conversations.contains(where: { $0.id == task }) else { return false }
            let title = "Paired agent observations"
            let entry = ConversationEntry(id: UUID(), requestID: task, goal: title,
                                          createdAt: time, updatedAt: time, reply: nil, status: .completed,
                                          target: nil, mode: "", receiptID: nil, steps: [step])
            next.conversations.insert(Conversation(id: task, title: title, createdAt: time,
                                                   updatedAt: time, entries: [entry]), at: 0)
        }
        guard commit(next) else { return false }
        return saved.conversations.contains { conversation in
            conversation.id == task && conversation.entries.contains { $0.steps.contains(step) }
        }
    }

    func finish(_ id: UUID, status: ConversationEntry.Status, receiptID: String? = nil,
                excludeFromMemory: Bool = false) {
        guard status != .running else { return }
        if update(id, terminal: true, change: { entry in
            if excludeFromMemory { entry.memorySource = nil }
            entry.status = status
            entry.receiptID = receiptID.map { Self.text($0, limit: 160) }
            Self.resolvePendingSteps(in: &entry)
            if !isPrivate, status == .uncertain, !entry.steps.contains(where: { $0.verification == .uncertain }) {
                entry.unresolvedResultAt = now()
            }
            return true
        }) {
            active.remove(id)
            didFinishTask.send()
        }
    }

    private func makeConversation() -> Conversation {
        let time = now()
        return Conversation(id: UUID(), title: "New conversation", createdAt: time, updatedAt: time, entries: [])
    }

    private func update(_ id: UUID, terminal: Bool = false, change: (inout ConversationEntry) -> Bool) -> Bool {
        guard active.contains(id) else { return false }
        var next = history
        for index in next.conversations.indices {
            var conversation = next.conversations[index]
            guard let entryIndex = conversation.entries.firstIndex(where: { $0.id == id && $0.status == .running })
            else { continue }
            guard change(&conversation.entries[entryIndex]) else { return false }
            let time = now()
            conversation.updatedAt = time
            conversation.entries[entryIndex].updatedAt = time
            next.conversations.remove(at: index)
            next.conversations.insert(conversation, at: 0)
            if commit(next) { return true }
            guard terminal, !isPrivate else { return false }
            // The live session has ended even if the last disk write failed.
            saved = next
            pendingResults.insert(id)
            return true
        }
        return false
    }

    private func interruptRunning(in history: inout History) -> Bool {
        var changed = false
        let time = now()
        for index in history.conversations.indices {
            for entry in history.conversations[index].entries.indices
                where history.conversations[index].entries[entry].status == .running {
                history.conversations[index].entries[entry].memorySource = nil
                history.conversations[index].entries[entry].status = .interrupted
                history.conversations[index].entries[entry].updatedAt = time
                Self.resolvePendingSteps(in: &history.conversations[index].entries[entry])
                history.conversations[index].updatedAt = time
                changed = true
            }
        }
        return changed
    }

    private func commit(_ proposed: History, failure: StorageFailure = .save) -> Bool {
        var next = proposed
        // One extra slot allows an empty draft even when saved history is full.
        while next.conversations.count > Self.conversationLimit ||
                next.conversations.filter({ !$0.entries.isEmpty }).count > Self.conversationLimit {
            if let empty = next.conversations.lastIndex(where: { $0.id != next.selectedID && $0.entries.isEmpty }) {
                next.conversations.remove(at: empty)
                continue
            }
            if next.conversations.count == Self.conversationLimit + 1,
               next.conversations.contains(where: { $0.id == next.selectedID && $0.entries.isEmpty }) { break }
            guard let index = next.conversations.lastIndex(where: {
                $0.id != next.selectedID && !$0.entries.contains { $0.status == .running }
            }) else {
                return false
            }
            next.conversations.remove(at: index)
        }

        var count = next.conversations.reduce(0) { $0 + $1.entries.count }
        while count > Self.entryLimit {
            guard let index = next.conversations.lastIndex(where: { $0.entries.contains { $0.status != .running } }),
                  let entry = next.conversations[index].entries.firstIndex(where: { $0.status != .running })
            else { return false }
            next.conversations[index].entries.remove(at: entry)
            count -= 1
        }

        if isPrivate {
            transient = next
            return true
        }
        return save(next, failure: failure)
    }

    private func save(_ next: History, failure operation: StorageFailure = .save) -> Bool {
        guard ownsHistory, !unreadable else { return false }
        do {
            if try recoveryArchive?.hasPendingClear() == true {
                requireClearRecovery()
                return false
            }
            if let file {
                _ = try taskRevision()
                let data = try JSONEncoder().encode(next)
                try file.write(data)
                loadedRevision = Self.revision(data)
            }
            pendingResults.removeAll()
            saved = next
            failure = nil
            return true
        } catch {
            if failure != .changed { failure = operation }
            return false
        }
    }

    private static func resolvePendingSteps(in entry: inout ConversationEntry) {
        for index in entry.steps.indices where entry.steps[index].verification == .pending {
            entry.steps[index].verification = .uncertain
        }
    }

    private static func text(_ input: String, limit: Int) -> String {
        // Defense in depth for common credential shapes. Call sites must still
        // exclude raw observations, credentials and protocol payloads.
        let sample = String(decoding: input.utf8.prefix(limit * 2), as: UTF8.self)
        let pattern = #"(?i)(?:bearer[ \t]+[^\s,;]+|\b(?:api[_ -]?key|token|password|secret)\s*[:=]\s*(?:"[^"]*"|'[^']*'|[^\s,;]+)|\b(?:sk-[a-z0-9_-]{8,}|gh[pousr]_[a-z0-9_]{8,}|AIza[a-z0-9_-]{20,}))"#
        let redacted = sample.replacingOccurrences(of: pattern, with: "[redacted]", options: .regularExpression)
        let bounded = String(decoding: redacted.utf8.prefix(limit), as: UTF8.self)
        return bounded.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
