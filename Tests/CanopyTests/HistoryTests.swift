import AppKit
import CanopyEngine
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct HistoryTests {
    private let noon = Date(timeIntervalSince1970: 1_710_072_000)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        return calendar
    }

    private func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("Canopy-History-" + UUID().uuidString)
    }

    private struct Kit {
        let folder: URL
        let file: URL
        let archiveFolder: URL
        let store: ConversationStore
        let archive: ReceiptArchive
        let model: HistoryModel
        let center: NotificationCenter
    }

    private func kit(clock: Date? = nil) -> Kit {
        let folder = folder()
        let file = folder.appendingPathComponent("Conversations/history.json")
        let archiveFolder = folder.appendingPathComponent("Receipts")
        let time = clock ?? noon
        let store = ConversationStore(fileURL: file, now: { time })
        let archive = ReceiptArchive(directory: archiveFolder)
        let center = NotificationCenter()
        let model = HistoryModel(store: store, archive: archive, now: { time }, calendar: calendar, center: center)
        return Kit(folder: folder, file: file, archiveFolder: archiveFolder, store: store, archive: archive,
                   model: model, center: center)
    }

    @discardableResult
    private func addTask(_ store: ConversationStore, _ goal: String, status: ConversationEntry.Status = .completed,
                         reply: String? = "Done.", target: String? = "Notes",
                         steps: [ConversationStep] = []) -> UUID {
        store.newConversation()
        let id = store.begin(goal: goal, target: target, mode: "Act")!
        if let reply { store.recordReply(reply, for: id) }
        for step in steps { store.recordStep(step, for: id) }
        store.finish(id, status: status)
        return id
    }

    private func receipt() -> RunReceipt {
        let timeline = [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                        RunReceipt.Mark(index: 1, phase: .complete, milliseconds: 900)]
        return RunReceipt(id: UUID(), phase: .complete, actions: 0, observations: 1, timeline: timeline,
                          dispatchCertainty: .notSent)
    }

    @Test func emptyHistoryIsFriendlyAndOffersNoSamples() async {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        #expect(kit.model.load == .loading)
        await kit.model.open()
        #expect(kit.model.load == .ready)
        #expect(kit.model.isEmpty && kit.model.sections.isEmpty && kit.model.selected == nil)
    }

    @Test func everyEndStateGetsPlainWordsAndTasksAreGroupedByDay() {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        let states: [(ConversationEntry.Status, String)] = [
            (.completed, "Completed"), (.preview, "Planned"), (.refused, "Declined"), (.blocked, "Couldn’t start"),
            (.failed, "Didn’t finish"), (.stopped, "Stopped"), (.interrupted, "Interrupted"), (.uncertain, "Not confirmed")]
        for (status, label) in states {
            addTask(kit.store, "Task \(label)", status: status)
            #expect(HistoryStatus.label(for: status) == label)
        }
        kit.model.refresh()
        #expect(kit.model.visibleTasks.count == states.count)
        #expect(kit.model.sections.map(\.title) == ["Today"])
        // Running is only ever shown for a task that is still going, and is never a final state.
        #expect(HistoryStatus.label(for: .running) == "Working")
    }

    @Test func tasksFromEarlierDaysLandInYesterdayAndEarlier() throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("history.json")
        var clock = noon
        let store = ConversationStore(fileURL: file, now: { clock })
        clock = noon.addingTimeInterval(-5 * 86_400)
        addTask(store, "Old one")
        clock = noon.addingTimeInterval(-86_400)
        addTask(store, "Yesterday one")
        clock = noon
        addTask(store, "Today one")
        let model = HistoryModel(store: store, archive: ReceiptArchive(directory: folder.appendingPathComponent("R")),
                                 now: { noon }, calendar: calendar, center: NotificationCenter())
        #expect(model.sections.map(\.title) == ["Today", "Yesterday", "Earlier"])
        #expect(model.sections.map { $0.tasks.map(\.title) } == [["Today one"], ["Yesterday one"], ["Old one"]])
    }

    @Test func searchFindsHindiAndSaysWhenNothingMatches() {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "नोट्स में खरीदारी की सूची बनाओ", reply: "सूची तैयार है।")
        addTask(kit.store, "Format the Q4 checklist")
        kit.model.refresh()
        kit.model.query = "खरीदारी"
        #expect(kit.model.visibleTasks.count == 1 && kit.model.isSearching)
        kit.model.query = "checklist"
        #expect(kit.model.visibleTasks.count == 1)
        kit.model.query = "zebra"
        #expect(kit.model.visibleTasks.isEmpty && kit.model.selected == nil)
        kit.model.query = ""
        #expect(kit.model.visibleTasks.count == 2)
    }

    @Test func privateTasksAreNeverSavedAndAreMarked() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved task")
        kit.store.setPrivate(true)
        addTask(kit.store, "Secret errand")
        kit.model.refresh()
        #expect(kit.model.isPrivate)
        #expect(kit.model.visibleTasks.map(\.title) == ["Secret errand"])
        let onDisk = try String(contentsOf: kit.file, encoding: .utf8)
        #expect(onDisk.contains("Saved task") && !onDisk.contains("Secret errand"))
        let reopened = ConversationStore(fileURL: kit.file)
        #expect(reopened.conversations.map(\.title) == ["Saved task"])
    }

    @Test func clearRemovesTheFilesKeepsOpenEffectsAndTellsOthers() async throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved task")
        try kit.archive.append(receipt())
        var heard = 0
        let token = kit.center.addObserver(forName: .runHistoryCleared, object: nil, queue: nil) { _ in heard += 1 }
        defer { kit.center.removeObserver(token) }
        kit.model.refresh()

        kit.model.clearAll()
        #expect(!FileManager.default.fileExists(atPath: kit.file.path))
        #expect(try kit.archive.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: kit.archiveFolder.appendingPathComponent("receipts.json").path))
        #expect(kit.model.isEmpty && kit.model.notice == nil && heard == 1)
        #expect(ConversationStore(fileURL: kit.file).conversations.isEmpty)
    }

    @Test func clearNamesOpenUnresolvedEffectsAndKeepsThem() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved task")
        try kit.archive.recordUnresolved(UnresolvedEffectRecord(
            id: "e1", effectID: "effect-1", attemptID: "attempt-1", certainty: .possiblySent, reason: "timeout"))
        kit.model.refresh()
        #expect(kit.model.unresolvedCount == 1 && kit.model.unresolvedWarning != nil)
        kit.model.clearAll()
        #expect(kit.model.isEmpty)
        #expect(kit.model.unresolvedCount == 1)
        #expect(kit.model.unresolvedWarning == "Pip couldn’t confirm 1 step. It may have changed something. Check it before deleting this record.")
        #expect(try kit.archive.unresolvedEffects().count == 1)
    }

    @Test func secondStepRemovesOnlyTheRecordsThatWereShown() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved task")
        try kit.archive.recordUnresolved(UnresolvedEffectRecord(
            id: "e1", effectID: "effect-1", attemptID: "attempt-1", certainty: .possiblySent, reason: "timeout"))
        kit.model.refresh()
        kit.model.clearAll()
        #expect(kit.model.hasKeptRecords)
        try kit.archive.recordUnresolved(UnresolvedEffectRecord(
            id: "e2", effectID: "effect-2", attemptID: "attempt-2", certainty: .possiblySent, reason: "later"))
        kit.model.removeKeptRecords()
        #expect(try kit.archive.unresolvedEffects().map(\.effectID) == ["effect-2"])
    }

    @Test func deletingOneTaskLeavesTheRest() {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Keep me")
        addTask(kit.store, "Delete me")
        kit.model.refresh()
        let doomed = kit.model.visibleTasks.first { $0.title == "Delete me" }!
        kit.model.delete(doomed)
        #expect(kit.model.visibleTasks.count == 2)
        kit.model.confirmDelete()
        #expect(kit.model.visibleTasks.map(\.title) == ["Keep me"])
        #expect(ConversationStore(fileURL: kit.file).conversations.map(\.title) == ["Keep me"])
    }

    @Test func doThisAgainOnlyFillsTheDraftAndCopyHasNoHiddenFields() {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Make a list", reply: "Here it is.")
        kit.model.refresh()
        var filled = [String]()
        kit.model.onReuse = { filled.append($0) }
        let task = kit.model.visibleTasks[0]
        kit.model.doAgain(task)
        #expect(filled == ["Make a list"])
        #expect(kit.model.copyText(for: task) == "Make a list\nHere it is.")
    }

    @Test func doThisAgainOnAnUnsureTaskAsksFirstAndNeverRuns() {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Rename it", status: .uncertain)
        addTask(kit.store, "Stopped one", status: .stopped)
        kit.model.refresh()
        var filled = [String]()
        kit.model.onReuse = { filled.append($0) }
        for task in kit.model.visibleTasks {
            kit.model.doAgain(task)
            #expect(kit.model.reuseCandidate?.id == task.id && filled.isEmpty)
            kit.model.reuseCandidate = nil
        }
        kit.model.doAgain(kit.model.visibleTasks[0])
        kit.model.confirmReuse()
        #expect(filled.count == 1)
    }

    @Test func savedHistoryFromEarlierVersionsOpensWithoutLoss() throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let directory = folder.appendingPathComponent("Conversations")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("history.json")
        let conversation = UUID().uuidString, entry = UUID().uuidString
        let json = """
        {"version":1,"selectedID":"\(conversation)","conversations":[{"id":"\(conversation)","title":"पुराना काम",
        "createdAt":700000000,"updatedAt":700000100,"entries":[{"id":"\(entry)","requestID":"\(UUID().uuidString)",
        "goal":"पुराना काम","createdAt":700000000,"updatedAt":700000100,"reply":"हो गया","status":"completed",
        "target":"Notes","mode":"Act","receiptID":"r-1","steps":[{"id":"s1","summary":"Read the note",
        "verification":"verified","timestamp":700000050}]}]}]}
        """
        try json.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let store = ConversationStore(fileURL: file)
        let model = HistoryModel(store: store, archive: ReceiptArchive(directory: folder.appendingPathComponent("R")))
        model.refresh()
        #expect(model.load == .ready)
        let task = try #require(model.visibleTasks.first)
        #expect(task.title == "पुराना काम" && task.entries.first?.reply == "हो गया")
        #expect(task.entries.first?.steps.map(\.summary) == ["Read the note"])
        #expect(task.entries.first?.receiptID == "r-1")
    }

    @Test func unreadableHistoryIsSaidPlainlyAndClearingStartsFresh() throws {
        let folder = folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let directory = folder.appendingPathComponent("Conversations")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("history.json")
        try "not json".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let store = ConversationStore(fileURL: file)
        let model = HistoryModel(store: store, archive: ReceiptArchive(directory: folder.appendingPathComponent("R")))
        model.refresh()
        #expect(model.load == .unreadable)
        model.clearAll()
        #expect(model.load == .ready && model.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: Pictures

    private func render(_ model: HistoryModel, name: String, dark: Bool) throws {
        guard let path = ProcessInfo.processInfo.environment["CANOPY_HISTORY_RENDER_DIR"] else { return }
        let view = NSHostingView(rootView: HistoryView(model: model).preferredColorScheme(dark ? .dark : .light))
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = Theme.Size.history
        view.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: view.frame, styleMask: [.borderless], backing: .buffered, defer: true)
        window.appearance = view.appearance
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let data = try #require(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: path).appendingPathComponent("history-\(name)-\(dark ? "dark" : "light").png"))
    }

    @Test func rendersEveryStateInLightAndDark() throws {
        for dark in [false, true] {
            let full = kit()
            defer { try? FileManager.default.removeItem(at: full.folder) }
            addTask(full.store, "Turn these rough notes into a checklist with due dates",
                    reply: "Updated Q4 Launch Checklist in Notes with 5 checklist items and checked every line.",
                    steps: [ConversationStep(id: "1", summary: "Read the open note", verification: .verified),
                            ConversationStep(id: "2", summary: "Applied checklist formatting", verification: .verified),
                            ConversationStep(id: "3", summary: "Saved the note", verification: .uncertain)])
            addTask(full.store, "Send the release summary email", status: .stopped, reply: nil, target: "Mail")
            addTask(full.store, "Delete the old archive folder", status: .refused, reply: nil, target: "Finder")
            addTask(full.store, "नोट्स में खरीदारी की सूची बनाओ और हर चीज़ के आगे तारीख़ लिखो",
                    reply: "सूची तैयार है। पाँच चीज़ें जोड़ीं और हर पंक्ति जाँच ली।", target: "नोट्स",
                    steps: [ConversationStep(id: "1", summary: "खुला हुआ नोट पढ़ा", verification: .verified)])
            full.model.refresh()
            try render(full.model, name: "full", dark: dark)
            let hindi = full.model.visibleTasks.first { $0.title.hasPrefix("नोट्स") }!
            full.model.select(hindi.id)
            try render(full.model, name: "hindi", dark: dark)
            full.model.query = "checklist"
            try render(full.model, name: "search", dark: dark)
            full.model.query = "zebra"
            try render(full.model, name: "nomatch", dark: dark)

            let empty = kit()
            defer { try? FileManager.default.removeItem(at: empty.folder) }
            try render(empty.model, name: "loading", dark: dark)
            empty.model.refresh()
            try render(empty.model, name: "empty", dark: dark)

            let unresolved = kit()
            defer { try? FileManager.default.removeItem(at: unresolved.folder) }
            addTask(unresolved.store, "Rename the report", status: .uncertain, reply: "I could not confirm it saved.")
            try unresolved.archive.recordUnresolved(UnresolvedEffectRecord(
                id: "e1", effectID: "effect-1", attemptID: "attempt-1", certainty: .possiblySent, reason: "timeout"))
            unresolved.model.refresh()
            try render(unresolved.model, name: "unresolved", dark: dark)

            let isolated = kit()
            defer { try? FileManager.default.removeItem(at: isolated.folder) }
            isolated.store.setPrivate(true)
            addTask(isolated.store, "A private errand")
            isolated.model.refresh()
            try render(isolated.model, name: "private", dark: dark)

            let broken = folder()
            defer { try? FileManager.default.removeItem(at: broken) }
            let directory = broken.appendingPathComponent("Conversations")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let file = directory.appendingPathComponent("history.json")
            try "x".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let model = HistoryModel(store: ConversationStore(fileURL: file),
                                     archive: ReceiptArchive(directory: broken.appendingPathComponent("R")))
            model.onRetry = {}
            model.refresh()
            #expect(model.load == .unreadable)
            try render(model, name: "unreadable", dark: dark)
        }
    }
}
