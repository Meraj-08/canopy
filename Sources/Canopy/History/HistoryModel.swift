import Combine
import CanopyEngine
import AppKit
import Foundation

/// What the History window needs from saved tasks. Real records only; private tasks live in
/// the store's memory and are never written. Clearing goes through `ReceiptArchive.clear`,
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

    @Published private(set) var load = Load.loading
    @Published var query = ""
    @Published private(set) var notice: String?
    @Published var confirmClear = false
    @Published var copied = false
    @Published private(set) var unresolvedCount = 0
    @Published var confirmRemoveKept = false
    @Published var deleteCandidate: Conversation?
    @Published var reuseCandidate: Conversation?
    private var keptRecords: [UnresolvedEffectRecord] = []
    var hasKeptRecords: Bool { !keptRecords.isEmpty }
    private let historyFileURL: URL
    /// Reloads the shared saved-history store. The window supplies it; without it "Try again" is not offered.
    var onRetry: (() -> Void)?
    var canRetry: Bool { onRetry != nil }

    let store: ConversationStore
    private let archive: ReceiptArchive
    private let now: () -> Date
    private let calendar: Calendar
    private let center: NotificationCenter
    /// Fills the panel with an earlier task's request so the person can edit and send it. It never runs anything.
    var onReuse: (String) -> Void = { _ in }
    private var changes: AnyCancellable?

    init(store: ConversationStore, archive: ReceiptArchive = ReceiptArchive(),
         now: @escaping () -> Date = { Date() }, calendar: Calendar = .current,
         center: NotificationCenter = .default, historyFileURL: URL = ConversationHistoryFile.defaultURL) {
        self.historyFileURL = historyFileURL
        self.store = store
        self.archive = archive
        self.now = now
        self.calendar = calendar
        self.center = center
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
        keptRecords = (try? archive.unresolvedEffects()) ?? []
        unresolvedCount = keptRecords.count
        load = store.storageError?.hasPrefix("Saved history couldn’t be opened") == true ? .unreadable : .ready
    }

    var isPrivate: Bool { store.isPrivate }
    var hasSaveProblem: Bool { load == .ready && store.storageError != nil }
    var isSearching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var isEmpty: Bool { store.conversations.isEmpty }

    var unresolvedWarning: String? {
        guard unresolvedCount > 0 else { return nil }
        let steps = unresolvedCount == 1 ? "1 step" : "\(unresolvedCount) steps"
        return "Pip couldn’t confirm \(steps). It may have changed something. Check it before deleting this record."

    }

    /// Tasks with something to show, newest first, grouped by day.
    var sections: [Section] {
        let tasks = store.search(query)
            .filter { !$0.entries.isEmpty }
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
        return tasks.first { $0.id == store.selectedID } ?? tasks.first
    }

    func select(_ id: UUID) { store.select(id) }

    func delete(_ task: Conversation) {
        deleteCandidate = task
    }

    func confirmDelete() {
        guard let task = deleteCandidate else { return }
        deleteCandidate = nil
        store.delete(task.id)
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
        switch entry.status {
        case .uncertain, .stopped, .interrupted, .failed: return true
        case .completed, .refused, .blocked, .preview: return false
        case .running: return !entry.steps.isEmpty
        }
    }

    /// The latest request of the task, ready to edit and send again.
    func doAgain(_ task: Conversation) {
        if mayHaveHappened(task) { reuseCandidate = task; return }
        fillPanel(with: task)
    }

    func confirmReuse() {
        guard let task = reuseCandidate else { return }
        reuseCandidate = nil
        fillPanel(with: task)
    }

    private func fillPanel(with task: Conversation) {
        guard let entry = task.entries.last, let text = store.reviewForReuse(entryID: entry.id) else { return }
        onReuse(text)
    }

    func copyText(for task: Conversation) -> String {
        task.entries.map { entry in
            [entry.goal, entry.reply].compactMap { $0 }.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    /// Deletes every saved task, then the saved records. Open unresolved effects are kept and named.
    func clearAll() {
        confirmClear = false
        store.clear()
        guard store.storageError == nil else {
            notice = "Couldn’t delete saved history. Nothing was changed."
            refresh()
            return
        }
        if !store.isPrivate {
            do {
                notice = nil
                keptRecords = try archive.clear().preservedEffects
            } catch {
                notice = "Saved tasks were deleted, but the activity records could not be cleared."
                refresh()
                return
            }
            center.post(name: .runHistoryCleared, object: nil)
        } else {
            notice = nil
        }
        refresh()
    }

    /// Second step: removes only the records the user was just shown, nothing newer.
    func removeKeptRecords() {
        confirmRemoveKept = false
        let shown = keptRecords
        guard !shown.isEmpty else { return }
        do {
            _ = try archive.removeUnresolved(matching: shown)
            keptRecords = []
            notice = nil
        } catch {
            notice = "Couldn’t delete those records. Nothing was changed."
        }
        refresh()
    }

    func time(for task: Conversation) -> String {
        ActivityClock.text(for: task.updatedAt, now: now(), calendar: calendar)
    }
}
