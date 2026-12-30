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
    static let clearQuestion = "Delete current history? This can’t be undone. To remove copies in Previous History too, choose Delete history in Settings."
    static let changedText = "History changed. Check it again before deleting."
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
        case saved([Conversation], Data, ReceiptArchive.ReadOnlySnapshot), transient([Conversation])
    }
    private var clearScope: ClearScope?
    /// Browsing stays inside the window: the live session never sees it.
    @Published private var chosenID: UUID?
    @Published var confirmClear = false
    @Published var confirmFresh = false
    @Published var copied = false
    @Published var confirmRemoveKept = false
    @Published var deleteCandidate: Conversation?
    @Published var reuseCandidate: Conversation?
    /// The records named in the confirmation. They are fixed when the dialog opens.
    @Published private(set) var pendingRemoval: [UnresolvedEffectRecord] = []
    private let appName: @MainActor (String?) -> String?
    private let historyFileURL: URL
    let store: ConversationStore
    private let archive: ReceiptArchive
    private let now: () -> Date
    private let calendar: Calendar
    private let center: NotificationCenter
    /// Fills the panel with an earlier task's request, and whether it was private, so the person can
    /// edit and send it. The host sets it; without it the button is not offered. It never runs anything.
    var onReuse: ((_ text: String, _ isPrivate: Bool) -> Void)?
    private var changes: AnyCancellable?
    private var completions: AnyCancellable?
    private var privacyChanges: AnyCancellable?

    init(store: ConversationStore, archive: ReceiptArchive = ReceiptArchive(),
         now: @escaping () -> Date = { Date() }, calendar: Calendar = .current,
         center: NotificationCenter = .default, historyFileURL: URL = ConversationHistoryFile.defaultURL,
         appName: @escaping @MainActor (String?) -> String? = HistoryView.appName) {
        self.appName = appName
        self.historyFileURL = historyFileURL
        self.store = store
        self.archive = archive
        self.now = now
        self.calendar = calendar
        self.center = center
        completions = store.didFinishTask.sink { [weak self] in self?.refresh() }
        privacyChanges = store.$isPrivate.dropFirst().sink { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.notice = nil
                self.problem = nil
                self.query = ""
                self.chosenID = nil
                self.deleteCandidate = nil
                self.reuseCandidate = nil
                self.clearScope = nil
                self.confirmClear = false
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
        if !store.ownsHistory && !isPrivate {
            activity = .unavailable
            load = .unreadable
            return
        }
        if isPrivate {
            activity = .unavailable
            load = .ready
            return
        }
        do { activity = .loaded(try archive.readOnlySnapshot()) }
        catch { activity = .unreadable }
        load = store.loadState == .unreadable ? .unreadable : .ready
    }

    var isPrivate: Bool { store.isPrivate }
    var hasSaveProblem: Bool { !isPrivate && problem == nil && store.failure == .save }
    var isSearching: Bool { !isPrivate && !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isEmpty: Bool { store.historyTasks.isEmpty }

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

    var canClear: Bool { canChange && (isPrivate ? !store.conversations.isEmpty : store.ownsHistory && recordsProblem == nil && store.failure != .recovery && store.failure != .changed) }

    func beginClear() {
        clearScope = nil
        refresh()
        guard canClear else { return }
        if isPrivate {
            clearScope = .transient(store.conversations)
        } else if case let .loaded(snapshot) = activity {
            do { clearScope = .saved(store.conversations, try store.taskRevision(), snapshot) }
            catch {
                problem = "Canopy couldn’t check your saved tasks."
                return
            }
        } else { return }
        confirmClear = true
    }

    var clearLabel: String { isPrivate ? "Forget private tasks…" : "Clear history…" }

    var clearPrompt: String {
        if isPrivate { return "Forget all private tasks in this session? Saved history isn’t touched." }
        let kept: Int
        if case .saved(_, _, let snapshot) = clearScope { kept = snapshot.unresolved.count }
        else if let count = records?.count { kept = count }
        else { return Self.clearQuestion }
        guard kept > 0 else { return Self.clearQuestion }
        return "\(Self.clearQuestion) \(kept == 1 ? "1 step Pip couldn’t confirm stays" : "\(kept) steps Pip couldn’t confirm stay") until you delete \(kept == 1 ? "its record" : "their records")."
    }

    /// Tasks with something to show, newest first, grouped by day.
    var sections: [Section] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let tasks = store.historyTasks
            .filter { task in
                guard !task.entries.isEmpty else { return false }
                return term.isEmpty || task.title.localizedStandardContains(term)
                    || task.entries.contains { HistoryStatus.effective($0).label.localizedStandardContains(term) }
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
        refresh()
        guard !isPrivate, canChange else { return }
        deleteCandidate = task
    }

    func confirmDelete() {
        guard let task = deleteCandidate else { return }
        deleteCandidate = nil
        problem = nil
        notice = nil
        guard canChange else { problem = Self.runningText; return }
        guard store.historyTasks.contains(task) else { problem = Self.changedText; return }
        store.delete(task.id)
        if store.conversations.contains(where: { $0.id == task.id }) {
            problem = "Couldn’t delete this task. Nothing was changed."
        }
        refresh()
    }

    var hasConflictingResult: Bool {
        !isPrivate && store.failure == .changed && store.unsavedFinish
    }

    func retry() {
        problem = nil
        switch store.reload() {
        case .currentHistory:
            notice = "Result saved in current history."
        case .previousHistory:
            notice = "Result saved in Previous History. To remove it, choose Delete history in Settings."
        case nil:
            notice = nil
        }
        refresh()
    }

    func startFresh() {
        confirmFresh = false
        guard canChange, store.failure == .recovery else { return }
        do {
            try store.startFresh()
            center.post(name: .runHistoryCleared, object: nil)
            problem = nil
            notice = "Started fresh. To remove the files in Previous History, choose Delete history in Settings."
        } catch {
            problem = "Canopy couldn’t set the files aside. Try again."
        }
        refresh()
    }

    var finderTarget: URL {
        if store.failure == .recovery, let folder = store.recoveryFolder { return folder }
        return FileManager.default.fileExists(atPath: historyFileURL.path) ? historyFileURL : historyFileURL.deletingLastPathComponent()
    }

    func showInFinder() {
        let target = finderTarget
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    /// Tasks that did not clearly finish may already have changed something on the Mac.
    func mayHaveHappened(_ task: Conversation) -> Bool {
        task.entries.contains { entry in
            switch HistoryStatus.effective(entry) {
            case .uncertain, .stopped, .interrupted, .failed: return true
            default: return !entry.steps.isEmpty && entry.steps.contains { $0.verification != .verified }
            }
        }
    }

    /// The latest request of the task, ready to edit and send again.
    func canReuse(_ task: Conversation) -> Bool {
        onReuse != nil && canChange && store.historyTasks.contains(task) && task.entries.last?.status != .running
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

    func copy(_ task: Conversation, write: (String) -> Bool) {
        guard store.historyTasks.contains(task) else { return }
        copied = write(copyText(for: task))
        problem = copied ? nil : "Canopy couldn’t copy this task."
    }

    func copyText(for task: Conversation) -> String {
        guard !isPrivate else { return "" }
        return task.entries.map { entry in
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
        case .transient(let shown):
            guard isPrivate, shown == store.conversations else { refresh(); return }
            for task in shown { store.delete(task.id) }
            notice = "Private tasks forgotten. Saved history wasn’t touched."
            refresh()
            return
        case .saved(let tasks, let revision, let snapshot):
            guard !isPrivate, tasks == store.conversations else { problem = Self.changedText; refresh(); return }
            clearSaved(revision: revision, snapshot: snapshot)
        }
        refresh()
    }

    private func clearSaved(revision: Data, snapshot: ReceiptArchive.ReadOnlySnapshot) {
        do {
            guard try store.taskRevision() == revision else { problem = Self.changedText; return }
            let kept = try archive.clearHistory(matching: snapshot, taskRevision: revision) {
                guard try store.taskRevision() == revision, store.clear() else {
                    throw ConversationHistoryFile.Failure.fileOperation
                }
            }
            center.post(name: .runHistoryCleared, object: nil)
            notice = kept == 0 ? "Current history was cleared."
                : "Current tasks were deleted. \(kept == 1 ? "1 step Pip couldn’t confirm was" : "\(kept) steps Pip couldn’t confirm were") kept."
        } catch {
            if (try? archive.hasPendingClear()) == true {
                store.requireClearRecovery()
            } else if error as? ReceiptArchive.Failure == .busy {
                problem = Self.changedText
            } else {
                problem = "Canopy couldn’t clear history. Please try again."
            }
        }
    }

    /// Fixes the list of records the confirmation will name.
    func beginRemovingRecords() {
        refresh()
        guard store.ownsHistory, canChange, recordsProblem == nil else { return }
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
        guard store.ownsHistory, !isPrivate, canChange, recordsProblem == nil, !shown.isEmpty else { return }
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
        guard !isPrivate else { return nil }
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty, task.title.localizedStandardRange(of: term) == nil else { return nil }
        let texts = task.entries.flatMap { entry in
            [entry.goal, entry.reply, appName(entry.target), entry.target, entry.taskNote?.summary]
                .compactMap { $0 } + entry.steps.map(\.summary)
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
