import Foundation
import Testing
@testable import CanopyBrainClient

/// Section 4 (replacing plain text in TextEdit with in-memory Restore) and
/// Section 6 (saving a never-saved TextEdit document to a new private file).
@MainActor
struct QuietReplaceSaveTests {
    private let textEditField = RiskControl(role: "AXTextArea", bundle: "com.apple.TextEdit")

    // MARK: - Section 4: Replace with working Restore

    @Test func plainTextEditReplaceRunsOnlyWithRestoreAndLimit() {
        let ready = QuietEdit(place: .privatePlainText, appleSigned: true, windowClear: true,
                              isPlainText: true, replacedCharacters: 4, restoreAvailable: true)
        #expect(GeneralAction.reviewedText("green", into: textEditField, replaces: true, quiet: ready) == .run)

        // Task-made plain-text document also runs.
        var madePlain = ready
        madePlain.place = .madeByTask
        #expect(GeneralAction.reviewedText("green", into: textEditField, replaces: true, quiet: madePlain) == .run)

        // Rich text (.rtf / non-plain task-made) ALWAYS asks because formatting is lost.
        var rtf = ready
        rtf.place = .privateFile
        #expect(GeneralAction.reviewedText("green", into: textEditField, replaces: true, quiet: rtf).asks)

        var madeRich = madePlain
        madeRich.isPlainText = false
        #expect(GeneralAction.reviewedText("green", into: textEditField, replaces: true, quiet: madeRich).asks)

        // Without working Restore, replace is a NO.
        var noRestore = ready
        noRestore.restoreAvailable = false
        #expect(GeneralAction.reviewedText("green", into: textEditField, replaces: true, quiet: noRestore).asks)

        // More than 2,048 characters replaced asks.
        var tooLarge = ready
        tooLarge.replacedCharacters = 2049
        #expect(GeneralAction.reviewedText("green", into: textEditField, replaces: true, quiet: tooLarge).asks)

        // Notes, Pages, web pages, and code editors never replace quietly.
        for bundle in ["com.apple.Notes", "com.apple.reminders", "com.apple.iCal",
                       "com.apple.iWork.Pages", "com.microsoft.VSCode"] {
            let other = RiskControl(role: "AXTextArea", bundle: bundle)
            #expect(GeneralAction.reviewedText("green", into: other, replaces: true, quiet: ready).asks, "\(bundle)")
        }
    }

    /// Restore is not on screen yet, and its saved text goes away with the session.
    /// So replacing text asks, even in a plain document the task made itself.
    @Test(arguments: ["ax_set", "type"]) func replacingTextAsksWhileThereIsNoRestore(kind: String) async throws {
        // `ax_set` replaces the whole field and `type` the selected words.
        let old = kind == "ax_set" ? "red blue red" : "blue"
        let quiet = QuietEdit(place: .madeByTask, appleSigned: true, windowClear: true, isPlainText: true,
                              replacedCharacters: old.count)
        let risk = GeneralAction.reviewedText("green", into: textEditField, replaces: true, approvedDestination: true,
                                              createdBlankDocument: true, quiet: quiet)
        #expect(risk.asks)
        #expect(GeneralAction.reviewedText("green", into: textEditField, replaces: false, quiet: quiet) == .run)

        let wire: [String: Any] = ["cmd_id": "edit", "kind": kind, "element": 1,
                                   "args": [kind == "type" ? "text" : "value": "green"], "permit": [
            "permit_id": "p", "session_id": "s", "cmd_id": "edit", "target_app": "com.apple.TextEdit", "frame_seq": 0,
            "issued_at": Date().timeIntervalSince1970, "expires_at": Date().timeIntervalSince1970 + 60,
            "signature": String(repeating: "0", count: 64)
        ]]
        let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        for answer in [nil, false, true] as [Bool?] {
            let gate = LiveExecutionAuthority(mode: .background)
            try #require(gate.admit(detector: nil))
            try #require(gate.beginCommand(revision: #require(gate.activeRevision), expiresAt: Date().timeIntervalSince1970 + 60))
            var asked = 0, writes = 0
            var confirm: ((String) async -> Bool)?
            if let answer { confirm = { _ in asked += 1; return answer } }
            let result = await GeneralAction.perform(action, authority: gate, risk: risk, confirm: confirm,
                current: { true }, recheck: { risk }, requireVerification: true,
                write: { writes += 1; return .delivered }, effect: { writes > 0 ? .verified("Matched") : .none }, evidence: "")
            #expect(gate.endCommand(result).ok == (answer == true))
            #expect(asked == (answer == nil ? 0 : 1) && writes == (answer == true ? 1 : 0))
        }
    }

    /// The executor must not claim a Restore. Change this together with a Restore the user can reach.
    @Test func nothingClaimsARestoreTheUserCannotReach() throws {
        #expect(!QuietEdit().restoreAvailable)
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../../Sources").standardizedFileURL
        let files = try #require(FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(files.count > 50)
        for file in files {
            let code = try String(contentsOf: file, encoding: .utf8)
            #expect(!code.contains(/restoreAvailable\s*[=:]\s*true/), "\(file.lastPathComponent)")
        }
    }

    @Test func restoreRestoresOnlyExactWrittenTextAndOffersCopyIfChanged() {
        let store = TextEditRestoreStore()
        var buffer = "red green red"
        let snap = store.record(documentName: "List.txt", oldText: "red blue red", writtenText: "red green red",
                                read: { buffer }, write: { buffer = $0; return true })
        #expect(store.latest == snap)
        // Exact match restores the old text.
        let restored = store.restore(id: snap.id)
        if case .restored = restored {} else { Issue.record("Expected restored, got \(restored)") }
        #expect(buffer == "red blue red")
        #expect(store.latest == nil)

        // If the user edited the document since, Restore must NOT overwrite their edit.
        buffer = "red green red (user edit)"
        let snap2 = store.record(documentName: "List.txt", oldText: "red blue red", writtenText: "red green red",
                                 read: { buffer }, write: { buffer = $0; return true })
        let outcome = store.restore(id: snap2.id)
        #expect(outcome == .changedCopyOffered(oldText: "red blue red"))
        #expect(buffer == "red green red (user edit)")
    }

    // MARK: - Section 6: Save never-saved TextEdit document to new file

    private func tempHome() throws -> (home: URL, docs: URL) {
        let home = FileManager.default.temporaryDirectory.appending(path: "qsave-" + UUID().uuidString)
        let docs = home.appending(path: "Documents")
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        return (home, docs)
    }

    private func validSave(home: URL, folder: URL, name: String = "notes.txt", panelExt: String? = "txt") -> QuietSave.Facts {
        QuietSave.Facts(
            bundle: "com.apple.TextEdit", appleSigned: true, madeByTask: true,
            documentWasNeverSaved: true, isNativeSavePanel: true, hasReplaceAlert: false,
            buttonLabel: "Save", folder: folder, fileName: name, panelExtension: panelExt, home: home
        )
    }

    @Test func savingANeverSavedTaskMadeDocumentToAFreePrivatePathRuns() throws {
        let (home, docs) = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        #expect(QuietSave.risk(validSave(home: home, folder: docs, name: "notes.txt")) == .run)
        #expect(QuietSave.risk(validSave(home: home, folder: docs, name: "notes.rtf")) == .run)
        #expect(QuietSave.risk(validSave(home: home, folder: docs, name: "notes", panelExt: "txt")) == .run)
    }

    @Test func existingFileSaveAsReplaceAlertAndNonPrivateFoldersAlwaysAsk() throws {
        let (home, docs) = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        // Existing file (including with appended extension) asks.
        try Data("old".utf8).write(to: docs.appending(path: "taken.txt"))
        #expect(QuietSave.risk(validSave(home: home, folder: docs, name: "taken.txt")).asks)
        #expect(QuietSave.risk(validSave(home: home, folder: docs, name: "taken", panelExt: "txt")).asks)

        // Save As on an existing file: NO.
        var saveAs = validSave(home: home, folder: docs)
        saveAs.documentWasNeverSaved = false
        #expect(QuietSave.risk(saveAs).asks)

        var notMade = validSave(home: home, folder: docs)
        notMade.madeByTask = false
        #expect(QuietSave.risk(notMade).asks)

        // Replace alert: NEVER answer it.
        var replaceAlert = validSave(home: home, folder: docs)
        replaceAlert.hasReplaceAlert = true
        #expect(QuietSave.risk(replaceAlert).asks)

        // Any button other than Save asks.
        var otherButton = validSave(home: home, folder: docs)
        otherButton.buttonLabel = "Replace"
        #expect(QuietSave.risk(otherButton).asks)

        // Disallowed extensions / hidden names / paths ask.
        for bad in ["run.sh", "script.command", ".hidden.txt", "a/b.txt", "a:b.txt", "noext"] {
            #expect(QuietSave.risk(validSave(home: home, folder: docs, name: bad, panelExt: nil)).asks, "\(bad)")
        }

        // Folder outside Desktop/Documents/Downloads or in Library/Cloud asks.
        let otherDir = home.appending(path: "Projects")
        try FileManager.default.createDirectory(at: otherDir, withIntermediateDirectories: true)
        #expect(QuietSave.risk(validSave(home: home, folder: otherDir)).asks)

        var cloud = validSave(home: home, folder: docs)
        cloud.folderFactsOverride = PrivatePlace.Facts(isLocalVolume: true, isCloudItem: true, parts: ["Documents"])
        #expect(QuietSave.risk(cloud).asks)
    }

    @Test func saveReadbackVerifiesFileExistsAndWindowMatchesPath() throws {
        let (home, docs) = try tempHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let target = docs.appending(path: "notes.txt")
        #expect(!QuietSave.verifySaved(expectedPath: target, windowDocument: target.absoluteString))
        try Data("hello".utf8).write(to: target)
        #expect(QuietSave.verifySaved(expectedPath: target, windowDocument: target.absoluteString))
        #expect(!QuietSave.verifySaved(expectedPath: target, windowDocument: docs.appending(path: "other.txt").absoluteString))
    }
}
