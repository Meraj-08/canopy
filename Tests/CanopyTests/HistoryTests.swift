import AppKit
import Combine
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
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = folder.appendingPathComponent("Conversations/history.json")
        let archiveFolder = folder.appendingPathComponent("RunHistory")
        let time = clock ?? noon
        let store = ConversationStore(fileURL: file, now: { time })
        let archive = ReceiptArchive(directory: archiveFolder)
        let center = NotificationCenter()
        let model = HistoryModel(store: store, archive: archive, now: { time }, calendar: calendar, center: center, historyFileURL: file)
        return Kit(folder: folder, file: file, archiveFolder: archiveFolder, store: store, archive: archive,
                   model: model, center: center)
    }

    @discardableResult
    private func addTask(_ store: ConversationStore, _ goal: String, status: ConversationEntry.Status = .completed,
                         reply: String? = "Done.", target: String? = "Notes",
                         steps: [ConversationStep] = [], receiptID: UUID? = nil) -> UUID {
        store.newConversation()
        let id = store.begin(goal: goal, target: target, mode: "Act")!
        if let reply { store.recordReply(reply, for: id) }
        for step in steps { store.recordStep(step, for: id) }
        store.finish(id, status: status, receiptID: receiptID?.uuidString)
        return id
    }

    private func receipt() -> RunReceipt {
        let timeline = [RunReceipt.Mark(index: 0, phase: .started, milliseconds: 0),
                        RunReceipt.Mark(index: 1, phase: .complete, milliseconds: 900)]
        return RunReceipt(id: UUID(), phase: .complete, actions: 0, observations: 1, timeline: timeline,
                          dispatchCertainty: .notSent)
    }

    @Test func failedBrainHistoryClearDoesNotReportSuccess() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Fixture")
        try Data("broken".utf8).write(to: kit.folder.appendingPathComponent("journal.sqlite"))
        kit.model.refresh()
        kit.model.beginClear()
        kit.model.clearAll()
        #expect(kit.model.notice == nil)
        #expect(kit.model.problem != nil)
        #expect(!kit.store.conversations.isEmpty)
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
            (.completed, "Reply"), (.preview, "Planned"), (.refused, "Declined"), (.blocked, "Couldn’t start"),
            (.failed, "Didn’t finish"), (.stopped, "Stopped"), (.interrupted, "Interrupted"), (.uncertain, "Not confirmed")]
        for (status, label) in states {
            addTask(kit.store, "Task \(label)", status: status)
            #expect(HistoryStatus.effective(kit.store.selectedConversation!.entries[0]).label == label)
        }
        kit.model.refresh()
        #expect(kit.model.visibleTasks.count == states.count)
        #expect(kit.model.sections.map(\.title) == ["Today"])
        // Running is only ever shown for a task that is still going, and is never a final state.
        #expect(HistoryStatus.running.label == "Working")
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

    @Test func privateTasksAreNeverSavedOrListed() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved task")
        kit.store.setPrivate(true)
        addTask(kit.store, "Secret errand")
        kit.model.refresh()
        #expect(kit.model.isPrivate)
        #expect(kit.store.historyTasks.isEmpty && kit.store.selectedConversation?.title == "Secret errand")
        #expect(kit.model.visibleTasks.isEmpty && kit.model.selected == nil)
        kit.model.query = "Secret errand"
        #expect(kit.model.isEmpty && kit.model.sections.isEmpty && !kit.model.isSearching)
        let onDisk = try String(contentsOf: kit.file, encoding: .utf8)
        #expect(onDisk.contains("Saved task") && !onDisk.contains("Secret errand"))
        kit.store.close()
        let reopened = ConversationStore(fileURL: kit.file)
        #expect(reopened.conversations.map(\.title) == ["Saved task"])
    }

    @Test func clearRemovesTheFilesKeepsOpenEffectsAndTellsOthers() async throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved task")
        try kit.archive.append(receipt())
        var heard = 0
        let token = kit.center.publisher(for: .runHistoryCleared).sink { _ in heard += 1 }
        defer { token.cancel() }
        kit.model.refresh()

        kit.model.beginClear()
        kit.model.clearAll()
        #expect(!FileManager.default.fileExists(atPath: kit.file.path))
        #expect(try kit.archive.list().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: kit.archiveFolder.appendingPathComponent("receipts.json").path))
        #expect(kit.model.isEmpty && kit.model.notice == "Current history was cleared." && kit.model.problem == nil && heard == 1)
        kit.store.close()
        #expect(ConversationStore(fileURL: kit.file).conversations.isEmpty)
    }

    @Test func clearNamesOpenUnresolvedEffectsAndKeepsThem() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved task")
        try kit.archive.recordUnresolved(UnresolvedEffectRecord(
            id: "e1", effectID: "effect-1", attemptID: "attempt-1", certainty: .possiblySent, reason: "timeout"))
        kit.model.refresh()
        #expect(kit.model.records?.count == 1)
        kit.model.beginClear()
        kit.model.clearAll()
        #expect(kit.model.isEmpty)
        #expect(kit.model.records?.count == 1)
        #expect(kit.model.unresolvedWarning == "Pip couldn’t confirm 1 step from earlier tasks. It may have changed something. Check it before deleting this record.")
        #expect(try kit.archive.unresolvedEffects().count == 1)
    }

    @Test func secondStepRemovesOnlyTheRecordsThatWereShown() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved task")
        try kit.archive.recordUnresolved(UnresolvedEffectRecord(
            id: "e1", effectID: "effect-1", attemptID: "attempt-1", certainty: .possiblySent, reason: "timeout"))
        kit.model.refresh()
        kit.model.beginClear()
        kit.model.clearAll()
        kit.model.beginRemovingRecords()
        #expect(kit.model.confirmRemoveKept && kit.model.pendingRemoval.count == 1)
        try kit.archive.recordUnresolved(UnresolvedEffectRecord(
            id: "e2", effectID: "effect-2", attemptID: "attempt-2", certainty: .possiblySent, reason: "later"))
        kit.model.removeKeptRecords()
        #expect(try kit.archive.unresolvedEffects().map(\.effectID) == ["effect-2"])
        #expect(kit.model.notice == "Deleted the record.")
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
        kit.store.close()
        #expect(ConversationStore(fileURL: kit.file).conversations.map(\.title) == ["Keep me"])
    }

    @Test func doThisAgainOnlyFillsTheDraftAndCopyHasNoHiddenFields() {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Make a list", reply: "Here it is.")
        kit.model.refresh()
        var filled = [String]()
        kit.model.onReuse = { text, _ in filled.append(text) }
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
        kit.model.onReuse = { text, _ in filled.append(text) }
        for task in kit.model.visibleTasks {
            kit.model.doAgain(task)
            #expect(kit.model.reuseCandidate?.id == task.id && filled.isEmpty)
            kit.model.reuseCandidate = nil
        }
        kit.model.doAgain(kit.model.visibleTasks[0])
        kit.model.confirmReuse()
        #expect(filled.count == 1)
    }

    private func step(_ id: String, _ verification: ConversationStep.Verification) -> ConversationStep {
        ConversationStep(id: id, summary: "Step \(id)", verification: verification)
    }

    private func record(_ id: String, receipt: UUID? = nil) -> UnresolvedEffectRecord {
        UnresolvedEffectRecord(id: id, effectID: "effect-\(id)", attemptID: "attempt-\(id)", receiptID: receipt,
                               certainty: .possiblySent, reason: "timeout")
    }

    @Test func statusFollowsStepEvidenceEverywhere() {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        let table: [(ConversationEntry.Status, [ConversationStep.Verification], HistoryStatus)] = [
            (.completed, [], .reply),
            (.completed, [.verified, .verified], .completed),
            (.completed, [.verified, .uncertain], .uncertain),
            (.completed, [.refused], .uncertain),
            (.completed, [.pending], .uncertain),
            (.stopped, [.verified], .stopped),
            (.uncertain, [.verified], .uncertain),
        ]
        for (index, row) in table.enumerated() {
            addTask(kit.store, "Task \(index)", status: row.0,
                    steps: row.1.enumerated().map { step("\(index)-\($0.offset)", $0.element) })
        }
        kit.model.query = "Completed"
        #expect(Set(kit.model.visibleTasks.map(\.title)) == ["Task 1"])
        for task in kit.store.conversations {
            let index = Int(task.title.dropFirst(5))!
            let entry = task.entries[0]
            #expect(HistoryStatus.effective(entry) == table[index].2, "row \(index)")
        }
    }

    @Test func browsingNeverTouchesTheSession() {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "First")
        addTask(kit.store, "Second")
        var changes = 0
        kit.store.onSelectionChange = { changes += 1 }
        let before = kit.store.selectedID
        kit.model.refresh()
        kit.model.select(kit.model.visibleTasks.last!.id)
        kit.model.query = "First"
        #expect(kit.model.selected?.title == "First")
        kit.model.query = ""
        #expect(changes == 0 && kit.store.selectedID == before)
        kit.store.close()
        #expect(ConversationStore(fileURL: kit.file).selectedID == before)
    }

    @Test func clearIsAllOrNothingWhileATaskRunsAndRechecksAtConfirm() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved task")
        try kit.archive.append(receipt())
        var heard = 0
        let token = kit.center.publisher(for: .runHistoryCleared).sink { _ in heard += 1 }
        defer { token.cancel() }
        kit.model.refresh()
        #expect(kit.model.canChange)
        kit.model.beginClear()
        kit.store.canChangeSelection = { false }
        #expect(!kit.model.canChange)
        kit.model.clearAll()
        #expect(kit.model.problem == HistoryModel.runningText)
        #expect(!kit.model.isEmpty && heard == 0)
        #expect(try kit.archive.list().count == 1)
        #expect(FileManager.default.fileExists(atPath: kit.file.path))
        kit.store.canChangeSelection = { true }
        kit.model.beginClear()
        kit.model.clearAll()
        #expect(kit.model.isEmpty && heard == 1 && kit.model.problem == nil)
    }

    @Test func forgetPrivateTasksPreservesSavedHistoryAndUnresolvedEffects() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved task")
        try kit.archive.recordUnresolved(record("e1"))
        kit.store.setPrivate(true)
        addTask(kit.store, "Secret errand")
        var heard = 0
        let token = kit.center.publisher(for: .runHistoryCleared).sink { _ in heard += 1 }
        defer { token.cancel() }
        kit.model.refresh()
        #expect(kit.model.bannerRecords.isEmpty && kit.model.unresolvedWarning == nil)
        #expect(kit.model.clearLabel == "Forget private tasks…")
        #expect(kit.model.clearPrompt.contains("Saved history isn’t touched"))
        kit.model.beginClear()
        kit.model.clearAll()
        #expect(kit.store.conversations.isEmpty && kit.model.isEmpty && heard == 0)
        #expect(try kit.archive.unresolvedEffects().count == 1)
        kit.store.setPrivate(false)
        kit.store.close()
        #expect(ConversationStore(fileURL: kit.file).conversations.map(\.title) == ["Saved task"])
    }

    @Test func recordsTiedToTheShownTaskAreTheOnlyOnesOffered() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        let receiptID = UUID()
        addTask(kit.store, "Rename it", status: .uncertain, receiptID: receiptID)
        try kit.archive.recordUnresolved(record("mine", receipt: receiptID))
        try kit.archive.recordUnresolved(record("other"))
        kit.model.refresh()
        #expect(kit.model.bannerRecords.map(\.id) == ["mine"])
        #expect(kit.model.unresolvedWarning?.contains("in this task") == true)
        kit.model.beginRemovingRecords()
        #expect(kit.model.removalQuestion.hasPrefix("Delete the record of steps"))
        kit.model.removeKeptRecords()
        #expect(try kit.archive.unresolvedEffects().map(\.id) == ["other"])
    }

    @Test func removalSaysWhenFewerWereRemovedThanShown() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        try kit.archive.recordUnresolved(record("a"))
        kit.model.refresh()
        kit.model.beginRemovingRecords()
        try kit.archive.reconcile(effectID: "effect-a", certainty: .notSent, reason: "checked")
        kit.model.removeKeptRecords()
        #expect(kit.model.notice == "Deleted 0 of 1 records. The rest had already changed.")
    }

    @Test func openingHistoryNeverRewritesTheRecords() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        try kit.archive.append(receipt())
        let path = kit.archiveFolder.appendingPathComponent("receipts.json")
        let handle = try FileHandle(forWritingTo: path)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("not a record\n".utf8))
        try handle.close()
        let files = try FileManager.default.contentsOfDirectory(atPath: kit.archiveFolder.path).sorted()
        let before = try Data(contentsOf: path)
        kit.model.refresh()
        #expect(kit.model.recordsProblem?.contains("damaged") == true)
        #expect(try Data(contentsOf: path) == before)
        #expect(try FileManager.default.contentsOfDirectory(atPath: kit.archiveFolder.path).sorted() == files)
    }

    @Test func privateHistoryCannotCopyOrReuseAnEntryEvenWithAHost() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        kit.store.setPrivate(true)
        addTask(kit.store, "Secret errand", reply: "Hidden reply")
        kit.model.refresh()
        let task = try #require(kit.store.conversations.first)
        kit.model.query = "reply"
        #expect(kit.model.matchSnippet(for: task) == nil)
        #expect(kit.model.copyText(for: task).isEmpty)
        kit.model.copy(task) { _ in Issue.record("Copied private task"); return false }
        kit.model.onReuse = { _, _ in Issue.record("Reused private task") }
        #expect(!kit.model.canReuse(task))
        kit.model.doAgain(task)
        #expect(kit.model.reuseCandidate == nil)
    }

    @Test func searchHitsShowTheMatchedPart() {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Tidy up", reply: "I moved the invoice into the Finance folder.")
        kit.model.refresh()
        kit.model.query = "invoice"
        #expect(kit.model.matchSnippet(for: kit.model.visibleTasks[0])?.contains("invoice") == true)
        kit.model.query = "tidy"
        #expect(kit.model.matchSnippet(for: kit.model.visibleTasks[0]) == nil)
    }

    @Test func failedClearOfADamagedFileKeepsSayingItCantBeRead() throws {
        let folder = folder()
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.appendingPathComponent("Conversations").path)
            try? FileManager.default.removeItem(at: folder)
        }
        let directory = folder.appendingPathComponent("Conversations")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("history.json")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        let model = HistoryModel(store: ConversationStore(fileURL: file),
                                 archive: ReceiptArchive(directory: folder.appendingPathComponent("R")),
                                 historyFileURL: file)
        model.refresh()
        #expect(model.load == .unreadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        model.beginClear()
        model.clearAll()
        #expect(model.load == .unreadable && model.problem != nil && model.canChange)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        model.beginClear()
        model.clearAll()
        #expect(model.load == .ready && model.problem == nil)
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
        let model = HistoryModel(store: store, archive: ReceiptArchive(directory: folder.appendingPathComponent("R")), historyFileURL: file)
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
        let model = HistoryModel(store: store, archive: ReceiptArchive(directory: folder.appendingPathComponent("R")), historyFileURL: file)
        model.refresh()
        #expect(model.load == .unreadable)
        model.beginClear()
        model.clearAll()
        #expect(model.load == .ready && model.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func privateConfirmationCannotReachHiddenOrSavedTasks() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Saved")
        let before = try Data(contentsOf: kit.file)
        kit.store.setPrivate(true)
        addTask(kit.store, "Hidden")
        kit.model.beginClear()
        addTask(kit.store, "New private task")
        kit.model.clearAll()
        #expect(kit.model.visibleTasks.isEmpty && kit.store.conversations.count == 2)
        kit.model.beginClear()
        kit.store.setPrivate(false)
        kit.model.clearAll()
        #expect(try Data(contentsOf: kit.file) == before)
    }

    @Test func failedArchiveReadIsNotZeroAndCannotClearTasks() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Keep")
        kit.model.refresh()
        kit.model.beginClear()
        try Data("broken".utf8).write(to: kit.archiveFolder.appendingPathComponent("receipts.json"))
        kit.model.clearAll()
        #expect(kit.model.records == nil && kit.model.recordsProblem != nil)
        #expect(!kit.model.canClear && kit.model.problem != nil)
        kit.store.close()
        #expect(ConversationStore(fileURL: kit.file).conversations.count == 1)
    }

    @Test func failedTaskRemovalRestoresOriginalArchive() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Keep")
        try kit.archive.append(receipt())
        try kit.archive.recordUnresolved(record("keep"))
        let file = kit.archiveFolder.appendingPathComponent("receipts.json")
        let before = try Data(contentsOf: file)
        let directory = kit.file.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path) }
        kit.model.refresh()
        kit.model.beginClear()
        kit.model.clearAll()
        #expect(kit.model.problem != nil && !kit.model.isEmpty)
        #expect(kit.store.failure == .clear && !kit.model.hasSaveProblem)
        #expect(try Data(contentsOf: file) == before)
        #expect(try !kit.archive.hasPendingClear())
        kit.model.delete(try #require(kit.model.selected))
        kit.model.confirmDelete()
        #expect(kit.store.failure == .delete && !kit.model.hasSaveProblem)
        kit.store.rename(try #require(kit.store.selectedID), to: "Rename")
        #expect(kit.store.failure == .save)
    }

    @Test func uncertainReuseCannotOutliveAChangedTaskOrRunTwice() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Unsure", status: .uncertain)
        let task = try #require(kit.model.selected)
        var drafts = [String]()
        kit.model.onReuse = { text, _ in drafts.append(text) }
        kit.model.doAgain(task)
        kit.store.rename(task.id, to: "Changed")
        kit.model.confirmReuse()
        #expect(drafts.isEmpty)
        let changed = try #require(kit.model.selected)
        kit.model.doAgain(changed)
        kit.model.confirmReuse()
        kit.model.confirmReuse()
        #expect(drafts == ["Unsure"])
        #expect(kit.store.conversations.first?.entries.count == 1)
    }

    @Test func reuseRechecksRunningAtConfirmation() {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Unsure", steps: [step("one", .uncertain)])
        var reused = false
        kit.model.onReuse = { _, _ in reused = true }
        kit.model.doAgain(kit.model.visibleTasks[0])
        #expect(kit.model.reuseCandidate != nil)
        kit.store.canChangeSelection = { false }
        kit.model.confirmReuse()
        #expect(!reused)
    }

    @Test func detailExpandsShortenedTitlesAndKeepsRenames() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        for request in ["नोट्स में खरीदारी की सूची बनाओ और हर चीज़ के आगे तारीख़ लिखो",
                        String(repeating: "Everyone’s notes ", count: 8) + "and next steps"] {
            addTask(kit.store, request)
            var task = try #require(kit.store.selectedConversation)
            #expect(task.title != request)
            #expect(kit.model.heading(for: task) == request)
            task.title = "Custom"
            #expect(kit.model.heading(for: task) == "Custom")
        }
    }

    @Test func unreadableUntilActualReloadAndClearRefusesRunningTask() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Keep")
        let file = ConversationHistoryFile(url: kit.file)
        let contents = try file.read()
        let before = try #require(contents)
        kit.store.close()
        try file.write(Data("broken".utf8))
        let store = ConversationStore(fileURL: kit.file, archive: kit.archive)
        let model = HistoryModel(store: store, archive: kit.archive, historyFileURL: kit.file)
        try file.write(before)
        model.refresh()
        #expect(store.failure == .open && model.load == .unreadable)
        #expect(store.begin(goal: "Do not replace", mode: "Ask") == nil)
        model.retry()
        #expect(store.failure == nil && store.loadState == .readable && model.selected?.title == "Keep")
        let id = try #require(store.begin(goal: "Still working", mode: "Ask"))
        #expect(!store.clear())
        store.finish(id, status: .completed)
        #expect(store.clear() && store.loadState == .empty)
    }

    @Test func mixedStatusesStayVisibleAndSearchable() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Rename", status: .uncertain, target: "TextEdit")
        let plan = try #require(kit.store.begin(goal: "Plan", mode: "Guide"))
        kit.store.finish(plan, status: .preview)
        let response = try #require(kit.store.begin(goal: "Explain", target: "Notes", mode: "Ask"))
        kit.store.recordReply("Here it is.", for: response)
        kit.store.finish(response, status: ConversationTurn.status("response"))
        kit.store.close()
        let reopened = ConversationStore(fileURL: kit.file)
        let task = try #require(reopened.selectedConversation)
        reopened.close()
        kit.store.reload()
        #expect(task.entries.map(HistoryStatus.effective) == [.uncertain, .preview, .reply])
        #expect(HistoryStatus.summary(task) == .uncertain)
        #expect(HistoryStatus.representative(task)?.target == "TextEdit")
        for term in ["Not confirmed", "Planned", "Reply"] {
            kit.model.query = term
            #expect(kit.model.selected?.id == task.id)
        }
        kit.model.query = "Completed"
        #expect(kit.model.selected == nil)
        kit.model.onReuse = { _, _ in Issue.record("Reused without confirmation") }
        kit.model.doAgain(task)
        #expect(kit.model.reuseCandidate == task)
        let legacy = try #require(kit.store.begin(goal: "Old request", mode: "Guide"))
        kit.store.finish(legacy, status: .completed)
        let last = try #require(kit.store.selectedConversation?.entries.last)
        #expect(HistoryStatus.effective(last) == .recorded)
    }

    @Test func refreshAtFinishAndConfirmPreservesNewerRecords() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        kit.model.refresh()
        let id = try #require(kit.store.begin(goal: "Rename", mode: "Act"))
        try kit.archive.recordUnresolved(record("one"))
        kit.store.finish(id, status: .uncertain)
        #expect(kit.model.unresolvedWarning?.contains("1 step") == true)
        try kit.archive.recordUnresolved(record("two"))
        kit.model.beginClear()
        #expect(kit.model.clearPrompt.contains("2 steps"))
        try kit.archive.recordUnresolved(record("three"))
        kit.model.refresh()
        #expect(kit.model.clearPrompt.contains("2 steps"))
        kit.model.clearAll()
        #expect(kit.model.problem != nil && !kit.model.isEmpty)
        kit.model.beginRemovingRecords()
        #expect(kit.model.pendingRemoval.count == 3)
        try kit.archive.recordUnresolved(record("four"))
        kit.model.refresh()
        kit.model.removeKeptRecords()
        #expect(try kit.archive.unresolvedEffects().map(\.id) == ["four"])
        let task = try #require(kit.model.selected)
        kit.model.delete(task)
        let followUp = try #require(kit.store.begin(goal: "New", mode: "Ask"))
        kit.store.finish(followUp, status: .completed)
        kit.model.confirmDelete()
        #expect(kit.store.selectedConversation?.entries.count == 2)
    }

    private enum Stop: Error { case simulated }

    private func interruptedClear(_ kit: Kit, at point: ReceiptArchive.ClearStage) throws {
        addTask(kit.store, "Keep task text out of the marker")
        try kit.archive.append(receipt())
        try kit.archive.recordUnresolved(record("keep"))
        let snapshot = try kit.archive.readOnlySnapshot()
        do {
            _ = try kit.archive.clearHistory(matching: snapshot, taskRevision: kit.store.taskRevision(),
                checkpoint: { stage in
                    if stage == point { throw Stop.simulated }
                }, removingTasks: {
                    if [.restoring, .restored, .truncating].contains(point) { throw ConversationHistoryFile.Failure.fileOperation }
                    try ConversationHistoryFile(url: kit.file).remove()
                })
            Issue.record("Clear should have been interrupted")
        } catch Stop.simulated {}
    }

    @Test func clearRetriesBeforeIntentButProtectsPendingRecovery() throws {
        for point: ReceiptArchive.ClearStage in [.backedUp, .marked] {
            let kit = kit()
            defer { try? FileManager.default.removeItem(at: kit.folder) }
            try interruptedClear(kit, at: point)
            let backup = kit.archiveFolder.appendingPathComponent(".clear-original")
            let original = try Data(contentsOf: backup)
            let marker = kit.archiveFolder.appendingPathComponent(".lock")
            let intent = try Data(contentsOf: marker)
            #expect(intent.isEmpty == (point == .backedUp))
            kit.model.beginClear()
            kit.model.clearAll()
            if point == .backedUp {
                #expect(kit.model.isEmpty && kit.model.problem == nil)
                #expect(try kit.archive.list().isEmpty)
                #expect(try kit.archive.unresolvedEffects().count == 1)
                #expect(!FileManager.default.fileExists(atPath: backup.path))
            } else {
                #expect(try Data(contentsOf: backup) == original)
                #expect(try Data(contentsOf: marker) == intent)
                #expect(try kit.archive.list().count == 1)
            }
        }
    }

    @Test func searchMatchesDisplayedAppNameAndBundleIdentifier() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Find the report", target: "com.google.Chrome")
        let model = HistoryModel(store: kit.store, archive: kit.archive, historyFileURL: kit.file,
                                 appName: { $0 == "com.google.Chrome" ? "Google Chrome" : nil })
        for term in ["Google Chrome", "com.google.Chrome"] {
            model.query = term
            let task = try #require(model.visibleTasks.first)
            #expect(task.title == "Find the report" && model.matchSnippet(for: task) == term)
        }
    }

    @Test func interruptedClearAndFailedRestoreRecoverExactlyOnce() throws {
        for point: ReceiptArchive.ClearStage in [.backedUp, .marked, .archiveCleared, .tasksCleared, .restoring, .restored, .truncating] {
            let kit = kit()
            defer { try? FileManager.default.removeItem(at: kit.folder) }
            try interruptedClear(kit, at: point)
            let marker = kit.archiveFolder.appendingPathComponent(".lock")
            let bytes = try Data(contentsOf: marker)
            #expect(bytes.count == (point == .backedUp ? 0 : 132) && !String(decoding: bytes, as: UTF8.self).contains("Keep task text"))
            if [.restoring, .restored, .truncating].contains(point) {
                #expect(bytes.prefix(4) == Data("UNDO".utf8))
            }
            let recovered = ConversationStore(fileURL: kit.file, archive: kit.archive)
            #expect(recovered.failure == .inUse)
            #expect(try Data(contentsOf: marker) == bytes)
            kit.store.close()
            recovered.reload()
            let restored = [.backedUp, .restoring, .restored, .truncating].contains(point)
            #expect(recovered.loadState == (restored ? .readable : .empty) && recovered.failure == nil)
            #expect(try kit.archive.list().count == (restored ? 1 : 0))
            #expect(!FileManager.default.fileExists(atPath: kit.archiveFolder.appendingPathComponent(".clear-original").path))
            #expect(try kit.archive.unresolvedEffects().map(\.id) == ["keep"])
            #expect(try Data(contentsOf: marker).isEmpty)
            addTask(recovered, "New task")
            try kit.archive.append(receipt())
            recovered.close()
            let again = ConversationStore(fileURL: kit.file, archive: kit.archive)
            #expect(again.selectedConversation?.title == "New task")
            #expect(try kit.archive.list().count == (restored ? 2 : 1))
        }
    }

    @Test func pendingClearBlocksNewWritesUntilRetry() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "First")
        let other = ConversationStore(fileURL: kit.file, archive: kit.archive)
        try interruptedClear(kit, at: .restoring)
        #expect(other.begin(goal: "Do not overwrite", mode: "Ask") == nil)
        #expect(other.failure == .inUse)
        kit.store.close()
        other.reload()
        #expect(other.failure == nil && other.loadState == .readable)
        #expect(other.begin(goal: "Ready", mode: "Ask") != nil)
    }

    @Test func replacedTasksPermitReceiptUndoButBlockForwardClear() throws {
        for stage: ReceiptArchive.ClearStage in [.restoring, .restored, .marked, .archiveCleared] {
            let kit = kit()
            defer { try? FileManager.default.removeItem(at: kit.folder) }
            try interruptedClear(kit, at: stage)
            let marker = kit.archiveFolder.appendingPathComponent(".lock")
            let backup = kit.archiveFolder.appendingPathComponent(".clear-original")
            let receipts = kit.archiveFolder.appendingPathComponent("receipts.json")
            let intent = try Data(contentsOf: marker)
            let original = try Data(contentsOf: backup)
            let current = try Data(contentsOf: receipts)
            kit.store.close()
            let replacement = Data(#"{"version":1,"conversations":[]}"#.utf8)
            try ConversationHistoryFile(url: kit.file).write(replacement)
            let reopened = ConversationStore(fileURL: kit.file, archive: kit.archive)
            #expect(try Data(contentsOf: kit.file) == replacement)
            if stage == .restoring || stage == .restored {
                #expect(reopened.failure == nil && reopened.loadState == .empty)
                #expect(try Data(contentsOf: receipts) == original)
                #expect(try Data(contentsOf: marker).isEmpty)
                #expect(!FileManager.default.fileExists(atPath: backup.path))
            } else {
                #expect(reopened.failure == .recovery)
                #expect(try Data(contentsOf: receipts) == current)
                #expect(try Data(contentsOf: marker) == intent)
                #expect(try Data(contentsOf: backup) == original)
            }
        }
    }

    @Test func damagedMarkerAndChangedFileNeverAuthorizeDeletion() throws {
        for damage in [true, false] {
            let kit = kit()
            defer { try? FileManager.default.removeItem(at: kit.folder) }
            try interruptedClear(kit, at: .marked)
            if damage {
                let marker = kit.archiveFolder.appendingPathComponent(".lock")
                var data = try Data(contentsOf: marker)
                data[40] ^= 1
                try data.write(to: marker)
            } else {
                try ConversationHistoryFile(url: kit.file).write(Data("changed".utf8))
            }
            let before = try Data(contentsOf: kit.file)
            kit.store.close()
            let store = ConversationStore(fileURL: kit.file, archive: kit.archive)
            #expect(store.failure == .recovery && store.loadState == .unreadable)
            #expect(!store.clear())
            #expect(try Data(contentsOf: kit.file) == before)
            #expect(try kit.archive.list().count == 1)
        }
    }

    @Test func appNamesAndCopyReflectActualResults() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Copy me")
        let task = try #require(kit.model.selected)
        kit.model.copy(task) { _ in false }
        #expect(!kit.model.copied && kit.model.problem != nil)
        kit.model.copy(task) { $0.contains("Copy me") }
        #expect(kit.model.copied && kit.model.problem == nil)
        #expect(HistoryView.appName("com.apple.TextEdit") == "TextEdit")
        #expect(HistoryView.appName("invalid.canopy.not-installed") == "App unavailable")
        #expect(HistoryView.appName("Notes") == "Notes")
    }

    @Test func ownershipRequiresFreshReloadAndPreventsResurrection() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        let other = ConversationStore(fileURL: kit.file)
        #expect(other.failure == .inUse && !other.clear())
        #expect(other.begin(goal: "Must not start", mode: "Ask") == nil)
        addTask(kit.store, "Old")
        let active = try #require(kit.store.begin(goal: "In progress", mode: "Act"))
        other.reload()
        #expect(other.failure == .inUse && !other.clear())
        #expect(!kit.store.clear())
        kit.store.finish(active, status: .completed)
        kit.model.beginClear()
        kit.model.clearAll()
        #expect(kit.model.isEmpty)
        kit.store.close()
        #expect(other.begin(goal: "Still blocked", mode: "Ask") == nil)
        other.reload()
        #expect(other.loadState == .empty)
        addTask(other, "New")
        kit.store.reload()
        #expect(kit.store.failure == .inUse && !kit.store.clear())
        other.close()
        kit.store.reload()
        #expect(kit.store.conversations.map(\.title) == ["New"])
    }

    @Test func settingsDeletionForgetsOnlySavedHistoryAndResetsRevision() throws {
        for privateMode in [false, true] {
            let kit = kit()
            defer { try? FileManager.default.removeItem(at: kit.folder) }
            addTask(kit.store, "Old")
            kit.store.setPrivate(privateMode)
            if privateMode { addTask(kit.store, "Private") }
            kit.store.savedHistoryWasDeleted()
            #expect(kit.store.selectedConversation?.title == (privateMode ? "Private" : "Old"))
            try ConversationHistoryFile(url: kit.file).remove()
            kit.store.savedHistoryWasDeleted()
            if privateMode { #expect(kit.store.selectedConversation?.title == "Private") }
            kit.store.setPrivate(false)
            #expect(kit.store.conversations.isEmpty)
            addTask(kit.store, "New")
            kit.store.reload()
            #expect(kit.store.conversations.map(\.title) == ["New"])
        }
    }

    @Test func retryPreservesConflictingResultAndAdoptsNewRevision() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Removed elsewhere")
        let id = try #require(kit.store.begin(goal: "Pending", mode: "Act"))
        let newer = Data(#"{"version":1,"conversations":[]}"#.utf8)
        try ConversationHistoryFile(url: kit.file).write(newer)
        kit.store.finish(id, status: .completed)
        #expect(kit.model.hasConflictingResult)
        let blocked = kit.archiveFolder.appendingPathComponent("Previous History")
        try Data().write(to: blocked)
        kit.model.retry()
        #expect(kit.model.hasConflictingResult && kit.model.notice == nil)
        #expect(try Data(contentsOf: kit.file) == newer)
        try FileManager.default.removeItem(at: blocked)
        kit.model.retry()
        #expect(kit.model.notice?.contains("Previous History") == true)
        #expect(kit.store.failure == nil && !kit.store.unsavedFinish && kit.store.conversations.isEmpty)
        #expect(try Data(contentsOf: kit.file) == newer)
        let previous = kit.archiveFolder.appendingPathComponent("Previous History")
        let names = try FileManager.default.contentsOfDirectory(atPath: previous.path)
        let result = try #require(names.first { $0.hasSuffix("-unsaved.json") })
        let data = try Data(contentsOf: previous.appendingPathComponent(result))
        let entries = try JSONDecoder().decode([ConversationEntry].self, from: data)
        #expect(entries.map(\.id) == [id] && entries.first?.status == .completed)
        addTask(kit.store, "Next")
        kit.store.reload()
        #expect(kit.store.conversations.map(\.title) == ["Next"])
    }

    @Test func retryAfterOriginalBytesReturnSavesToCurrentHistory() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        let id = try #require(kit.store.begin(goal: "Retry", mode: "Act"))
        let file = ConversationHistoryFile(url: kit.file)
        let original = try Data(contentsOf: kit.file)
        try file.write(Data(#"{"version":1,"conversations":[]}"#.utf8))
        kit.store.finish(id, status: .completed)
        #expect(kit.model.hasConflictingResult)
        try file.write(original)
        kit.model.retry()
        #expect(kit.model.notice == "Result saved in current history.")
        #expect(!FileManager.default.fileExists(atPath: kit.archiveFolder.appendingPathComponent("Previous History").path))
        kit.store.close()
        kit.store.reload()
        let entry = try #require(kit.store.selectedConversation?.entries.last)
        #expect(entry.id == id && entry.status == .completed)
    }

    @Test func retryAfterPermissionsRecoverAndFileChangesReportsPreviousHistory() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        let id = try #require(kit.store.begin(goal: "Retry", mode: "Act"))
        let directory = kit.file.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
        kit.store.finish(id, status: .uncertain)
        #expect(kit.store.failure == .save && kit.store.unsavedFinish)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
        let newer = Data(#"{"version":1,"conversations":[]}"#.utf8)
        try ConversationHistoryFile(url: kit.file).write(newer)
        kit.model.retry()
        #expect(kit.model.notice?.contains("Previous History") == true)
        #expect(try Data(contentsOf: kit.file) == newer)
        let previous = kit.archiveFolder.appendingPathComponent("Previous History")
        let files = try FileManager.default.contentsOfDirectory(at: previous, includingPropertiesForKeys: nil)
        let result = try #require(files.first { $0.lastPathComponent.hasSuffix("-unsaved.json") })
        let entries = try JSONDecoder().decode([ConversationEntry].self, from: Data(contentsOf: result))
        #expect(entries.count == 1 && entries.first?.id == id && entries.first?.status == .uncertain)
    }

    @Test func externalRevisionRefusesSaveAndClear() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        addTask(kit.store, "Old")
        let newer = Data(#"{"version":1,"conversations":[]}"#.utf8)
        try ConversationHistoryFile(url: kit.file).write(newer)
        kit.model.beginClear()
        #expect(!kit.model.confirmClear && kit.store.failure == .changed)
        #expect(kit.store.begin(goal: "Do not resurrect", mode: "Ask") == nil)
        #expect(!kit.store.clear())
        #expect(try Data(contentsOf: kit.file) == newer)
        kit.model.retry()
        #expect(kit.model.isEmpty && kit.store.failure == nil)
    }

    @Test func failedFinishReleasesTurnExactlyOnceAndRetryPersists() throws {
        for quit in [false, true] {
            let kit = kit()
            defer { try? FileManager.default.removeItem(at: kit.folder) }
            let id = try #require(kit.store.begin(goal: "Rename", mode: "Act"))
            kit.store.recordStep(step("pending", .pending), for: id)
            let receiptID = UUID()
            try kit.archive.recordUnresolved(record("one", receipt: receiptID))
            var completions = 0
            let observation = kit.store.didFinishTask.sink { completions += 1 }
            defer { observation.cancel() }
            let directory = kit.file.deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
            kit.store.finish(id, status: .uncertain, receiptID: receiptID.uuidString)
            kit.store.finish(id, status: .completed)
            let entry = try #require(kit.model.selected?.entries.last)
            #expect(completions == 1 && entry.status == .uncertain && entry.steps.first?.verification == .uncertain)
            #expect(kit.model.canChange && kit.store.failure == .save && kit.store.unsavedFinish)
            #expect(kit.model.unresolvedWarning?.contains("in this task") == true)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
            if quit { kit.store.close() }
            kit.model.retry()
            #expect(kit.store.failure == nil && !kit.store.unsavedFinish)
            let recovered = try #require(kit.model.selected?.entries.last)
            #expect(recovered.status == (quit ? .interrupted : .uncertain))
            #expect(recovered.receiptID == (quit ? nil : receiptID.uuidString))
            #expect(recovered.steps.first?.verification == .uncertain)
            kit.model.beginClear()
            kit.model.clearAll()
            #expect(kit.model.isEmpty && kit.model.records?.count == 1)
        }
    }

    @Test func nextSuccessfulWriteIncludesUnsavedResult() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        let id = try #require(kit.store.begin(goal: "First", mode: "Act"))
        let directory = kit.file.deletingLastPathComponent().path
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directory)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory) }
        kit.store.finish(id, status: .stopped)
        #expect(kit.store.unsavedFinish)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
        addTask(kit.store, "Second")
        #expect(!kit.store.unsavedFinish)
        kit.store.close()
        kit.store.reload()
        let first = kit.store.conversations.first { $0.title == "First" }
        #expect(first?.entries.first?.status == .stopped)
    }

    @Test func failedFinishDuringRecoveryPreservesUnsavedResultWhenStartingFresh() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        let id = try #require(kit.store.begin(goal: "Keep", mode: "Act"))
        try kit.archive.recordUnresolved(record("keep"))
        let marker = kit.archiveFolder.appendingPathComponent(".lock")
        try Data("damaged".utf8).write(to: marker)
        var completions = 0
        let observation = kit.store.didFinishTask.sink { completions += 1 }
        defer { observation.cancel() }
        kit.store.finish(id, status: .uncertain)
        kit.store.finish(id, status: .completed)
        #expect(completions == 1 && kit.store.unsavedFinish && kit.store.failure == .recovery)
        #expect(kit.store.selectedConversation?.entries.last?.status == .uncertain)
        #expect(!kit.store.clear())
        kit.model.confirmFresh = true
        kit.model.startFresh()
        #expect(kit.model.isEmpty && kit.model.records?.count == 1 && kit.store.failure == nil)
        let previous = kit.archiveFolder.appendingPathComponent("Previous History")
        let names = try FileManager.default.contentsOfDirectory(atPath: previous.path)
        let saved = try #require(names.first { $0.hasSuffix("-unsaved.json") })
        let bytes = try Data(contentsOf: previous.appendingPathComponent(saved))
        #expect(String(decoding: bytes, as: UTF8.self).contains("uncertain"))
    }

    @Test func emptyBackupCanBeSetAsideAndCurrentClearLeavesCopies() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        try interruptedClear(kit, at: .marked)
        let backup = kit.archiveFolder.appendingPathComponent(".clear-original")
        try Data().write(to: backup)
        kit.store.close()
        kit.model.retry()
        #expect(kit.store.failure == .recovery)
        kit.model.confirmFresh = true
        kit.model.startFresh()
        #expect(kit.store.failure == nil && kit.model.records?.map(\.id) == ["keep"])
        let previous = kit.archiveFolder.appendingPathComponent("Previous History")
        let names = try FileManager.default.contentsOfDirectory(atPath: previous.path)
        let empty = try #require(names.first { $0.hasSuffix("-original.json") })
        #expect(try Data(contentsOf: previous.appendingPathComponent(empty)).isEmpty)
        addTask(kit.store, "Current")
        kit.model.beginClear()
        #expect(kit.model.clearPrompt.contains("current history") && kit.model.clearPrompt.contains("Settings"))
        kit.model.clearAll()
        #expect(kit.model.isEmpty && kit.model.notice?.contains("Current") == true)
        #expect(try FileManager.default.contentsOfDirectory(atPath: previous.path).sorted() == names.sorted())
    }

    @Test func missingUndoBackupRequiresExplicitFreshStart() throws {
        let kit = kit()
        defer { try? FileManager.default.removeItem(at: kit.folder) }
        try interruptedClear(kit, at: .restoring)
        let before = try Data(contentsOf: kit.file)
        try FileManager.default.removeItem(at: kit.archiveFolder.appendingPathComponent(".clear-original"))
        kit.store.close()
        kit.model.retry()
        #expect(kit.store.failure == .recovery && kit.model.finderTarget.path == kit.archiveFolder.path)
        #expect(try Data(contentsOf: kit.file) == before)
        kit.model.confirmFresh = true
        kit.model.startFresh()
        #expect(kit.model.isEmpty && kit.model.records?.count == 1 && kit.store.failure == nil)
        let previous = kit.archiveFolder.appendingPathComponent("Previous History")
        let names = try FileManager.default.contentsOfDirectory(atPath: previous.path)
        let saved = try #require(names.first { $0.hasSuffix("-history.json") })
        #expect(try Data(contentsOf: previous.appendingPathComponent(saved)) == before)
        #expect(kit.store.begin(goal: "Fresh task", mode: "Ask") != nil)
    }

    // MARK: Pictures

    private func render(_ model: HistoryModel, name: String, dark: Bool) throws {
        guard let path = ProcessInfo.processInfo.environment["CANOPY_HISTORY_RENDER_DIR"] else { return }
        if let states = ProcessInfo.processInfo.environment["CANOPY_HISTORY_RENDER_STATES"],
           !states.split(separator: ",").contains(Substring(name)) { return }
        let view = NSHostingView(rootView: HistoryView(model: model).preferredColorScheme(dark ? .dark : .light))
        view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = Theme.Size.history
        view.frame = CGRect(origin: .zero, size: size)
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
            full.model.onReuse = { _, _ in }
            full.model.select(full.model.visibleTasks.first { $0.title.hasPrefix("Turn") }!.id)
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

            try Data("broken".utf8).write(to: empty.archiveFolder.appendingPathComponent("receipts.json"))
            empty.model.refresh()
            try render(empty.model, name: "activity-error", dark: dark)

            let unresolved = kit()
            defer { try? FileManager.default.removeItem(at: unresolved.folder) }
            let tiedReceipt = UUID()
            addTask(unresolved.store, "Rename the report", status: .uncertain, reply: "I could not confirm it saved.", receiptID: tiedReceipt)
            try unresolved.archive.recordUnresolved(record("e1", receipt: tiedReceipt))
            unresolved.model.refresh()
            try render(unresolved.model, name: "unresolved", dark: dark)

            unresolved.model.beginClear()
            unresolved.model.clearAll()
            try render(unresolved.model, name: "kept", dark: dark)
            unresolved.model.beginRemovingRecords()
            unresolved.model.removeKeptRecords()
            try render(unresolved.model, name: "removed", dark: dark)
            full.model.query = ""
            full.store.canChangeSelection = { false }
            try render(full.model, name: "busy", dark: dark)

            let isolated = kit()
            defer { try? FileManager.default.removeItem(at: isolated.folder) }
            isolated.store.setPrivate(true)
            addTask(isolated.store, "A private errand")
            isolated.model.refresh()
            try render(isolated.model, name: "private", dark: dark)

            addTask(isolated.store, "Summarize the meeting notes and include everyone’s decisions, any remaining questions, and the next steps. Group each step by owner and include the agreed due dates.")
            try render(isolated.model, name: "long", dark: dark)

            let mixed = kit()
            defer { try? FileManager.default.removeItem(at: mixed.folder) }
            addTask(mixed.store, "Rename the report", status: .uncertain, reply: "I couldn’t confirm the change.", target: "com.apple.TextEdit")
            let next = try #require(mixed.store.begin(goal: "What was its old name?", target: "Notes", mode: "Ask"))
            mixed.store.recordReply("It was called Budget.", for: next)
            mixed.store.finish(next, status: .completed)
            mixed.model.onReuse = { _, _ in }
            mixed.model.refresh()
            try render(mixed.model, name: "mixed", dark: dark)

            let broken = folder()
            defer { try? FileManager.default.removeItem(at: broken) }
            let directory = broken.appendingPathComponent("Conversations")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let file = directory.appendingPathComponent("history.json")
            try "x".write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let model = HistoryModel(store: ConversationStore(fileURL: file),
                                     archive: ReceiptArchive(directory: broken.appendingPathComponent("R")), historyFileURL: file)
            model.refresh()
            #expect(model.load == .unreadable)
            try render(model, name: "unreadable", dark: dark)
            let pending = kit()
            defer { try? FileManager.default.removeItem(at: pending.folder) }
            try interruptedClear(pending, at: .marked)
            try Data("damaged".utf8).write(to: pending.archiveFolder.appendingPathComponent(".lock"))
            pending.store.close()
            let recovery = HistoryModel(store: ConversationStore(fileURL: pending.file, archive: pending.archive),
                                        archive: pending.archive, historyFileURL: pending.file)
            recovery.refresh()
            try render(recovery, name: "recovery", dark: dark)
            recovery.confirmFresh = true
            recovery.startFresh()
            try render(recovery, name: "fresh", dark: dark)
            let second = HistoryModel(store: ConversationStore(fileURL: mixed.file), archive: mixed.archive)
            second.refresh()
            try render(second, name: "in-use", dark: dark)
            let saving = kit()
            defer { try? FileManager.default.removeItem(at: saving.folder) }
            let taskID = try #require(saving.store.begin(goal: "Rename the report", mode: "Act"))
            let directoryPath = saving.file.deletingLastPathComponent().path
            try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: directoryPath)
            saving.store.finish(taskID, status: .uncertain)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directoryPath)
            try render(saving.model, name: "unsaved", dark: dark)
            saving.model.retry()
            try render(saving.model, name: "retried", dark: dark)

            let conflict = kit()
            defer { try? FileManager.default.removeItem(at: conflict.folder) }
            let id = try #require(conflict.store.begin(goal: "Rename the report", mode: "Act"))
            let newer = Data(#"{"version":1,"conversations":[]}"#.utf8)
            try ConversationHistoryFile(url: conflict.file).write(newer)
            conflict.store.finish(id, status: .uncertain)
            try render(conflict.model, name: "conflict", dark: dark)
            conflict.model.retry()
            try render(conflict.model, name: "preserved", dark: dark)
            addTask(conflict.store, "New task")
            conflict.model.beginClear()
            conflict.model.clearAll()
            try render(conflict.model, name: "cleared", dark: dark)
        }
    }
}
