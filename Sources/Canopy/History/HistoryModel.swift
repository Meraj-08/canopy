import Combine
import CanopyEngine
import AppKit
import Foundation

/// What the History window needs from saved tasks. Real records only; private tasks live in
/// the store's memory and are never written. Clearing goes through `ReceiptArchive.clearHistory`,
/// which keeps unresolved effects and says so.
@MainActor
final class HistoryModel: ObservableObject {
    enum Load: Equatable { case loading, ready, unreadable }

    struct Section: Identifiable, Equatable {
        let title: String
        let tasks: [Conversation]
        var id: String { title }
    }

    static let saveProblemText = "Pip couldn’t save this task to history. The task itself is not affected."
    static let unreadableText = "Saved history couldn’t be opened."
    static let clearQuestion = "Delete all tasks saved on this Mac? This can’t be undone."
    static let runningText = "A task is running, so nothing was deleted. Stop the task first."

    @Published private(set) var load = Load.loading
    @Published var query = ""
    /// What just happened, in plain words.
    @Published private(set) var notice: String?
    /// Something that went wrong, shown next to the banner until the next action.
    @Published private(set) var problem: String?
    enum Activity {
        case unavailable, unreadable, loaded(ReceiptArchive.ReadOnlySnapshot)
    }
    @Published private(set) var activity = Activity.unavailable
    var records: [UnresolvedEffectRecord]? {
        guard !isPrivate, case let .loaded(snapshot) = activity else { return nil }
        return snapshot.unresolved
    }
    private enum ClearScope {
        case saved, transient([UUID])
    }
    private var clearScope: ClearScope?
    /// Browsing stays inside the window: the live session never sees it.
    @Published private var chosenID: UUID?
    @Published var confirmClear = false
    @Published var copied = false
    @Published var confirmRemoveKept = false
    @Published var deleteCandidate: Conversation?
    @Published var reuseCandidate: Conversation?
    /// The records named in the confirmation. They are fixed when the dialog opens.
    @Published private(set) var pendingRemoval: [UnresolvedEffectRecord] = []
    private let historyFileURL: URL
    /// Reloads the shared saved-history store. The window supplies it; without it "Try again" is not offered.
    var onRetry: (() -> Void)?
    var canRetry: Bool { onRetry != nil }

    let store: ConversationStore
    private let archive: ReceiptArchive
    private let now: () -> Date
    private let calendar: Calendar
    private let center: NotificationCenter
    /// Fills the panel with an earlier task's request, and whether it was private, so the person can
    /// edit and send it. The host sets it; without it the button is not offered. It never runs anything.
    var onReuse: ((_ text: String, _ isPrivate: Bool) -> Void)?
    private var changes: AnyCancellable?
    private var privacyChanges: AnyCancellable?

    init(store: ConversationStore, archive: ReceiptArchive = ReceiptArchive(),
         now: @escaping () -> Date = { Date() }, calendar: Calendar = .current,
         center: NotificationCenter = .default, historyFileURL: URL = ConversationHistoryFile.defaultURL) {
        self.historyFileURL = historyFileURL
        self.store = store
        self.archive = archive
        self.now = now
        self.calendar = calendar
        self.center = center
        privacyChanges = store.$isPrivate.dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.notice = nil
                self.problem = nil
                self.query = ""
                self.chosenID = nil
                self.pendingRemoval = []
                self.confirmRemoveKept = false
                self.refresh()
            }
        }
        changes = store.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.objectWillChange.send() }
        }
    }

    /// Opening the window shows a short loading state, then whatever really is saved.
    func open() async {
        if load == .loading { await Task.yield() }
        refresh()
    }

    func refresh() {
        if isPrivate {
            activity = .unavailable
            load = .ready
            return
        }
        do { activity = .loaded(try archive.readOnlySnapshot()) }
        catch { activity = .unreadable }
        load = store.storageError != nil && !historyFileIsReadable() ? .unreadable : .ready
    }

    private struct SavedHistory: Decodable {
        let version: Int
        let conversations: [Conversation]
        let selectedID: UUID?
    }

    private func historyFileIsReadable() -> Bool {
        do {
            guard let data = try ConversationHistoryFile(url: historyFileURL).read() else { return true }
            return try JSONDecoder().decode(SavedHistory.self, from: data).version == 1
        } catch { return false }
    }

    var isPrivate: Bool { store.isPrivate }
    var hasSaveProblem: Bool { !isPrivate && load == .ready && store.storageError != nil }
    var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isEmpty: Bool { store.conversations.isEmpty }

    private func receiptIDs(of task: Conversation) -> Set<String> {
        Set(task.entries.compactMap { $0.receiptID?.lowercased() })
    }

    private func tied(_ records: [UnresolvedEffectRecord], to ids: Set<String>) -> [UnresolvedEffectRecord] {
        records.filter { record in record.receiptID.map { ids.contains($0.uuidString.lowercased()) } ?? false }
    }

    /// The records the banner is about: those tied to the task shown, else records no listed task owns.
    /// Private tasks never show saved records.
    var bannerRecords: [UnresolvedEffectRecord] {
        guard let records else { return [] }
        if let task = selected {
            let own = tied(records, to: receiptIDs(of: task))
            if !own.isEmpty { return own }
        }
        let listed = Set(store.conversations.flatMap { receiptIDs(of: $0) })
        return records.filter { record in !(record.receiptID.map { listed.contains($0.uuidString.lowercased()) } ?? false) }
    }

    private var bannerIsForTask: Bool {
        guard let records, let task = selected else { return false }
        return !tied(records, to: receiptIDs(of: task)).isEmpty
    }

    var unresolvedWarning: String? {
        let count = bannerRecords.count
        guard count > 0 else { return nil }
        let steps = count == 1 ? "1 step" : "\(count) steps"
        if bannerIsForTask {
            return "Pip couldn’t confirm \(steps) in this task. It may have changed something. Check it before deleting \(count == 1 ? "this record" : "these records")."
        }
        return "Pip couldn’t confirm \(steps) from earlier tasks. \(count == 1 ? "It" : "They") may have changed something. Check \(count == 1 ? "it" : "them") before deleting \(count == 1 ? "this record" : "these records")."
    }

    var removeRecordsLabel: String { bannerRecords.count == 1 ? "Delete the record…" : "Delete these records…" }

    var recordsProblem: String? {
        guard !isPrivate else { return nil }
        switch activity {
        case .unavailable: return nil
        case .unreadable: return "Canopy couldn’t check its activity records. Nothing was changed."
        case .loaded(let snapshot):
            let count = snapshot.damagedLines
            guard count > 0 else { return nil }
            return "\(count == 1 ? "1 activity record is" : "\(count) activity records are") damaged. Canopy left the file unchanged."
        }
    }

    var removalQuestion: String {
        let n = pendingRemoval.count
        return "Delete \(n == 1 ? "the record" : "\(n) records") of steps Pip couldn’t confirm? You won’t be able to check \(n == 1 ? "it" : "them") afterwards."
    }

    var canChange: Bool {
        store.canChangeSelection() && !store.conversations.contains { $0.entries.contains { $0.status == .running } }
    }

    var canClear: Bool { canChange && (isPrivate ? !visibleTasks.isEmpty : recordsProblem == nil) }

    func beginClear() {
        guard canClear else { return }
        clearScope = isPrivate ? .transient(visibleTasks.map(\.id)) : .saved
        confirmClear = true
    }

    var clearLabel: String { isPrivate ? "Forget these private tasks…" : "Clear history…" }

    var clearPrompt: String {
        if isPrivate { return "Forget the private tasks shown here? Saved history isn’t touched." }
        guard let kept = records?.count, kept > 0 else { return Self.clearQuestion }
        return "\(Self.clearQuestion) \(kept == 1 ? "1 step Pip couldn’t confirm stays" : "\(kept) steps Pip couldn’t confirm stay") until you delete \(kept == 1 ? "its record" : "their records")."
    }

    /// Tasks with something to show, newest first, grouped by day.
    var sections: [Section] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let tasks = store.conversations
            .filter { task in
                guard let last = task.entries.last else { return false }
                return term.isEmpty || task.title.localizedStandardContains(term)
                    || HistoryStatus.label(for: HistoryStatus.effective(last)).localizedStandardContains(term)
                    || matchSnippet(for: task) != nil
            }
            .sorted { $0.updatedAt > $1.updatedAt }
        var today = [Conversation](), yesterday = [Conversation](), earlier = [Conversation]()
        let start = calendar.startOfDay(for: now())
        for task in tasks {
            let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: task.updatedAt), to: start).day ?? 9
            if days <= 0 { today.append(task) } else if days == 1 { yesterday.append(task) } else { earlier.append(task) }
        }
        return [Section(title: "Today", tasks: today), Section(title: "Yesterday", tasks: yesterday),
                Section(title: "Earlier", tasks: earlier)].filter { !$0.tasks.isEmpty }
    }

    var visibleTasks: [Conversation] { sections.flatMap(\.tasks) }

    /// The task shown on the right: the chosen one if it is still listed, else the first.
    var selected: Conversation? {
        let tasks = visibleTasks
        return tasks.first { $0.id == chosenID } ?? tasks.first
    }

    func select(_ id: UUID) { chosenID = id }

    func delete(_ task: Conversation) {
        deleteCandidate = task
    }

    func confirmDelete() {
        guard let task = deleteCandidate else { return }
        deleteCandidate = nil
        problem = nil
        notice = nil
        guard canChange else { problem = Self.runningText; return }
        store.delete(task.id)
        if store.conversations.contains(where: { $0.id == task.id }) {
            problem = "Couldn’t delete this task. Nothing was changed."
        }
        refresh()
    }

    func retry() {
        onRetry?()
        refresh()
    }

    func showInFinder() {
        let target = FileManager.default.fileExists(atPath: historyFileURL.path) ? historyFileURL : historyFileURL.deletingLastPathComponent()
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    /// Tasks that did not clearly finish may already have changed something on the Mac.
    func mayHaveHappened(_ task: Conversation) -> Bool {
        guard let entry = task.entries.last else { return false }
        if entry.steps.contains(where: { $0.verification == .pending || $0.verification == .uncertain }) { return true }
        switch HistoryStatus.effective(entry) {
        case .uncertain, .stopped, .interrupted, .failed: return true
        case .completed, .refused, .blocked, .preview: return false
        case .running: return !entry.steps.isEmpty
        }
    }

    /// The latest request of the task, ready to edit and send again.
    func canReuse(_ task: Conversation) -> Bool {
        onReuse != nil && canChange && task.entries.last?.status != .running
    }

    func doAgain(_ task: Conversation) {
        guard canReuse(task) else { return }
        if mayHaveHappened(task) { reuseCandidate = task; return }
        fillPanel(with: task)
    }

    func confirmReuse() {
        guard let task = reuseCandidate else { return }
        reuseCandidate = nil
        fillPanel(with: task)
    }

    private func fillPanel(with task: Conversation) {
        guard canReuse(task), let entry = task.entries.last, let text = store.reviewForReuse(entryID: entry.id) else { return }
        onReuse?(text, isPrivate)
    }

    /// The store makes a short sidebar title from the first 80 UTF-8 bytes.
    /// Expand that title in detail, but preserve any title chosen by the user.
    func heading(for task: Conversation) -> String {
        guard task.entries.count == 1, let request = task.entries.first?.goal else { return task.title }
        let firstLine = request.components(separatedBy: .newlines)[0]
        let automatic = String(decoding: firstLine.utf8.prefix(80), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return task.title == automatic ? request : task.title
    }

    func copyText(for task: Conversation) -> String {
        task.entries.map { entry in
            [entry.goal, entry.reply].compactMap { $0 }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// All or nothing: nothing is deleted while a task runs, and the check is made again here, at the moment of confirming.
    func clearAll() {
        confirmClear = false
        notice = nil
        problem = nil
        defer { clearScope = nil }
        guard canChange else { problem = Self.runningText; refresh(); return }
        guard let scope = clearScope else { return }
        switch scope {
        case .saved:
            guard !isPrivate else { refresh(); return }
        case .transient(let ids):
            guard isPrivate else { refresh(); return }
            for id in ids { store.delete(id) }
            notice = "Private tasks forgotten. Saved history wasn’t touched."
            refresh()
            return
        }
        do {
            let kept = try archive.clearHistory {
                store.clear()
                guard store.storageError == nil, store.conversations.isEmpty else {
                    throw ConversationHistoryFile.Failure.fileOperation
                }
            }
            center.post(name: .runHistoryCleared, object: nil)
            notice = kept == 0 ? "Everything was deleted."
                : "Saved tasks were deleted. \(kept == 1 ? "1 step Pip couldn’t confirm was" : "\(kept) steps Pip couldn’t confirm were") kept."
        } catch {
            problem = "Canopy couldn’t clear history. Please try again."
        }
        refresh()
    }

    /// Fixes the list of records the confirmation will name.
    func beginRemovingRecords() {
        guard canChange, recordsProblem == nil else { return }
        pendingRemoval = bannerRecords
        confirmRemoveKept = !pendingRemoval.isEmpty
    }

    /// Removes only the records named in the dialog, then says how many really went.
    func removeKeptRecords() {
        confirmRemoveKept = false
        notice = nil
        problem = nil
        let shown = pendingRemoval
        pendingRemoval = []
        guard !isPrivate, canChange, recordsProblem == nil, !shown.isEmpty else { return }
        do {
            let removed = try archive.removeUnresolved(matching: shown)
            notice = removed == shown.count
                ? "Deleted \(removed == 1 ? "the record" : "\(removed) records")."
                : "Deleted \(removed) of \(shown.count) records. The rest had already changed."
        } catch {
            problem = "Couldn’t delete those records. Nothing was changed."
        }
        refresh()
    }

    /// While searching, the part of the task that matched, so a hit makes sense.
    func matchSnippet(for task: Conversation) -> String? {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, task.title.localizedStandardRange(of: term) == nil else { return nil }
        let texts = task.entries.flatMap { entry in
            [entry.goal, entry.reply, entry.target].compactMap { $0 } + entry.steps.map(\.summary)
        }
        for text in texts {
            guard let range = text.localizedStandardRange(of: term) else { continue }
            let start = text.index(range.lowerBound, offsetBy: -30, limitedBy: text.startIndex) ?? text.startIndex
            let end = text.index(range.upperBound, offsetBy: 60, limitedBy: text.endIndex) ?? text.endIndex
            return (start > text.startIndex ? "…" : "") + text[start..<end] + (end < text.endIndex ? "…" : "")
        }
        return nil
    }

    func time(for task: Conversation) -> String {
        ActivityClock.text(for: task.updatedAt, now: now(), calendar: calendar)
    }
}
