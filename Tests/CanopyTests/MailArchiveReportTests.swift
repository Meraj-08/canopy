import Foundation
import SwiftUI
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct MailArchiveReportTests {
    private typealias Mail = MailWorkflow<Int>
    private let time = Date(timeIntervalSince1970: 1_800_000_000)
    private let goal = #"In Mail, archive messages matching "failed PR" in "Inbox" of account "Work", keeping the newest 5"#
    private let answer = "I archived 3 matching messages in Mail and kept the newest 5."

    /// Only integer handles. The real workflow must see the exact survivors
    /// twice, plus an archive undo command. The last row is unrelated.
    private func mailActions(
        matching: Int, keeping: Int,
        afterPrepare: ((Mail, LiveExecutionAuthority) throws -> LiveExecutionAuthority)? = nil
    ) async throws -> (DesktopAction, DesktopResult) {
        let now = Date().timeIntervalSince1970
        func command(_ operation: String) throws -> DesktopAction {
            let args: [String: Any] = ["operation": operation, "review": "required", "target": "Work",
                                       "value": "Inbox", "text": "failed PR", "count": keeping]
            let permit: [String: Any] = ["session_id": "s", "permit_id": operation, "cmd_id": operation,
                                         "target_app": "com.apple.mail", "issued_at": now, "expires_at": now + 8,
                                         "frame_seq": 1, "signature": "fixture"]
            let bytes = try JSONSerialization.data(withJSONObject: ["cmd_id": operation, "kind": "mail",
                                                                    "permit": permit, "args": args])
            return try JSONDecoder().decode(DesktopAction.self, from: bytes)
        }
        let grant = UUID()
        var authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        let archived = matching - keeping
        let archiveUndo = archived == 1 ? "Undo Archive Message" : "Undo Archive \(archived) Messages"
        var written = false
        var selected: [Int] = []
        func observe(_: MailRequest, _: Mail.Scope?) -> Mail.Snapshot? {
            var selection = SelectionReading<Int>(complete: true)
            selection.add(10, selected: [20]) { _ in "Inbox" }
            selection.add(30, selected: selected) { _ in "Selected" }
            let first = written ? archived + 1 : 1
            let rows = (first...(matching + 1)).map {
                Mail.Message(row: $0, header: $0 > matching ? "Passed PR" : "Failed PR",
                             received: Date(timeIntervalSince1970: Double($0)))
            }
            return .init(account: "Work", mailbox: "Inbox", window: 100, sidebar: 10, mailboxRow: 20, list: 30,
                         messages: rows, selection: selection, target: 40,
                         undo: written ? archiveUndo : "other")
        }
        let mail = Mail(snapshot: observe, write: { input in
            switch input {
            case .select(30, let rows): selected = rows
            case .press(40):
                written = true
                selected = []
            default: Issue.record("Unexpected Mail input")
            }
            return .delivered
        }, selectionReady: { true }, current: { true }, grounded: { true }, reviewState: .init(),
           makeHold: { _, _ in { nil } }, liveMailbox: { _, _ in ("Work", "Inbox") },
           readSelectedRows: { $0 == 30 ? selected : [20] }, finalEvidence: observe)
        func execute(_ action: DesktopAction) async throws -> DesktopResult {
            let revision = try #require(authority.activeRevision)
            let expiresAt = try #require(action.permit?.expiresAt)
            try #require(authority.beginCommand(revision: revision, expiresAt: expiresAt))
            let result = await mail.run(action, grant: grant, authority: authority, repeated: false, pace: .quick,
                sleep: { _ in }, review: { _, _ in { _ in true } }, risk: { .ask("Review archive") })
            return authority.endCommand(result)
        }
        try #require(await execute(command("prepare")).verified)
        if let afterPrepare { authority = try afterPrepare(mail, authority) }
        let action = try command("archive")
        return (action, try await execute(action))
    }

    private func receipt(matching: Int = 8, keeping: Int = 5) async throws -> (DesktopAction, DesktopResult) {
        let (action, result) = try await mailActions(matching: matching, keeping: keeping)
        try #require(result.mailArchiveCounts != nil)
        return (action, result)
    }

    @Test func detachClearsTheReviewBeforeReattach() async throws {
        let suite = "MailDetach." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let live = LiveSessionController(defaults: defaults, foreground: { nil },
                                         conversations: ConversationStore(inMemory: true))
        let (_, result) = try await mailActions(matching: 8, keeping: 5) { mail, oldAuthority in
            let prior = DesktopActionExecutor(ownerToken: "fixture", authority: oldAuthority)
            prior.connect(to: live.readGate)
            prior.isolatedMail = mail
            live.authority = oldAuthority
            live.executor = prior
            live.detachSession()
            try #require(live.executor == nil && oldAuthority.activeRevision == nil)

            let authority = LiveExecutionAuthority(mode: .drive)
            let admitted = authority.admit(startMonitor: { { true } })
            try #require(admitted)
            let reattached = DesktopActionExecutor(ownerToken: "fixture", authority: authority)
            reattached.connect(to: live.readGate)
            live.authority = authority
            live.executor = reattached
            // Retain the fixture's state and grant across the attach so
            // clearing the review is what prevents the archive.
            reattached.isolatedMail = mail
            return authority
        }
        #expect(result.dispatchCertainty == .notSent)
        #expect(result.message == "Review the messages before archiving. Messages were already selected.")
        #expect(result.mailArchiveCounts == nil)
    }

    private func start(_ store: ConversationStore, target: String = "com.apple.mail",
                       mode: BrainExecutionMode = .drive) throws -> ConversationTurn {
        try #require(ConversationTurn(store: store, requestID: UUID(), goal: goal, target: target, mode: mode))
    }

    private func archive(_ store: ConversationStore) async throws {
        let turn = try start(store)
        let (action, result) = try await receipt()
        let kind = TaskFollowUp.recordedKind(for: action, goal: goal, verified: result.verified)
        turn.record(id: "prepare", kind: "mail_prepare", result: .success("untrusted"))
        turn.pending(id: action.id, review: false, kind: action.kind)
        turn.recordReview(id: action.id, decision: .approved)
        turn.record(id: action.id, kind: kind, result: result)
        turn.record(id: action.id, kind: kind, result: .success("duplicate"))
        turn.finish(.completed, summary: "Done")
    }

    @Test func exactScopedReceiptSurvivesReopenAndIsRemovedWithChat() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/history.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConversationStore(fileURL: url, now: { time })
        try await archive(store)
        let entry = try #require(store.selectedConversation?.entries.last)
        #expect(entry.steps.map(\.summary) == ["Mail Prepare", "Mail Archive"])
        #expect(entry.taskNote?.verifiedCount == 2)
        #expect(entry.taskNote?.summary.contains("Review approved · Mail Archive verified · 3 archived, 5 kept") == true)
        #expect(TaskFollowUp.archiveReport(in: store, now: time)?.message == answer)
        let bytes = try String(contentsOf: url, encoding: .utf8)
        #expect(!bytes.contains("screen text") && !bytes.contains("verified 99") && !bytes.contains(answer))
        store.close()

        let reopened = ConversationStore(fileURL: url, now: { time })
        #expect(TaskFollowUp.archiveReport(in: reopened, now: time.addingTimeInterval(60))?.message == answer)
        #expect(TaskFollowUp.archiveReport(in: reopened, now: time.addingTimeInterval(-1)) == nil)
        #expect(TaskFollowUp.archiveReport(in: reopened, now: time.addingTimeInterval(1800)) == nil)
        let id = try #require(reopened.selectedID)
        reopened.newConversation()
        #expect(TaskFollowUp.archiveReport(in: reopened, now: time) == nil)
        reopened.select(id)
        #expect(TaskFollowUp.archiveReport(in: reopened, now: time)?.message == answer)
        reopened.delete(id)
        #expect(TaskFollowUp.archiveReport(in: reopened, now: time) == nil)
        #expect(try !String(contentsOf: url, encoding: .utf8).contains("mailArchiveCounts"))
    }

    @Test func oneMatchAndZeroKeptComeFromTheVerifiedReceipt() async throws {
        let (action, result) = try await receipt(matching: 1, keeping: 0)
        let request = try #require(TaskFollowUp.changingKeepCount(0, in: goal))
        let store = ConversationStore(inMemory: true, now: { time })
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: request,
                                                 target: "com.apple.mail", mode: .drive))
        let kind = TaskFollowUp.recordedKind(for: action, goal: request, verified: result.verified)
        turn.record(id: action.id, kind: kind, result: result)
        turn.finish(.completed, summary: "Mail archive verified 99, kept 1")
        #expect(TaskFollowUp.archiveReport(in: store, now: time)?.message == "I archived 1 matching message in Mail and kept 0.")
    }

    @Test func invalidResultsAndLegacyEvidenceNeverSupplyCounts() async throws {
        let (_, original) = try await receipt()
        func altered(ok: Bool = true, verified: Bool = true, partial: Bool = false,
                     certainty: DispatchCertainty = .observedEffect) -> DesktopResult {
            var result = DesktopResult(ok: ok, verified: verified, message: "screen text",
                                       evidence: "Mail archive verified 99, kept 1", retryable: false,
                                       partialChange: partial, dispatchCertainty: certainty)
            result.mailArchiveCounts = original.mailArchiveCounts
            return result
        }
        for (kind, result) in [
            ("mail_archive", altered(ok: false)), ("mail_archive", altered(verified: false)),
            ("mail_archive", altered(partial: true)), ("mail_archive", altered(certainty: .notSent)),
            ("mail_archive", altered(certainty: .possiblySent)), ("mail_archive", altered(certainty: .dispatched)),
            ("mail_prepare", altered()), ("mail_search", altered()), ("mail", altered()),
            ("mail_archive", .success("Mail archive verified 3, kept 5"))
        ] {
            let store = ConversationStore(inMemory: true, now: { time })
            let turn = try start(store)
            turn.record(id: "step", kind: kind, result: result)
            turn.finish(.completed, summary: "Mail archive verified 3, kept 5")
            #expect(store.selectedConversation?.entries.last?.steps.last?.taskProgress?.mailArchiveCounts == nil)
            #expect(TaskFollowUp.archiveReport(in: store, now: time) == nil)
        }
    }

    @Test func privateReceiptsAndWrongTargetsAreNotRetained() async throws {
        let (_, result) = try await receipt()
        for (isPrivate, target, mode) in [(true, "com.apple.mail", BrainExecutionMode.drive),
                                          (false, "example.test", .drive), (false, "com.apple.mail", .dryRun)] {
            let store = ConversationStore(inMemory: true, now: { time })
            store.setPrivate(isPrivate)
            let turn = try start(store, target: target, mode: mode)
            turn.record(id: "step", kind: "mail_archive", result: result)
            turn.finish(.completed, summary: "Done")
            #expect(store.selectedConversation?.entries.last?.steps.last?.taskProgress?.mailArchiveCounts == nil)
            #expect(TaskFollowUp.archiveReport(in: store, now: time) == nil)
        }
    }

    @Test func excludedTurnSourcesNeverSaveCounts() async throws {
        let (_, result) = try await receipt()
        for source in ["app notes", "preview", "live voice"] {
            let store = ConversationStore(inMemory: true, now: { time })
            let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: goal,
                                                     target: "com.apple.mail", mode: .drive,
                                                     liveVoice: source == "live voice", transientReply: source == "preview"))
            if source == "app notes" {
                let suite = "MailArchiveReportTests." + UUID().uuidString
                let defaults = try #require(UserDefaults(suiteName: suite))
                defer { defaults.removePersistentDomain(forName: suite) }
                let live = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
                live.markAppNotesAttached(to: turn, appName: "Mail")
                try #require(turn.usedAppNotes)
            }
            turn.record(id: "step", kind: "mail_archive", result: result)
            turn.finish(.completed, summary: "Done")
            let step = try #require(store.selectedConversation?.entries.last?.steps.last)
            #expect(step.taskProgress?.mailArchiveCounts == nil)
            #expect(TaskFollowUp.archiveReport(in: store, now: time) == nil)
        }
    }

    @Test func noFallbackToEarlierOrAmbiguousReceipts() async throws {
        let store = ConversationStore(inMemory: true, now: { time })
        try await archive(store)
        store.setPrivate(true)
        #expect(TaskFollowUp.archiveReport(in: store, now: time) == nil)
        store.setPrivate(false)
        let (_, result) = try await receipt()
        let newer = try start(store)
        #expect(TaskFollowUp.archiveReport(in: store, now: time) == nil)
        newer.record(id: "a", kind: "mail_archive", result: result)
        newer.finish(.interrupted, summary: "Done")
        #expect(TaskFollowUp.archiveReport(in: store, now: time) == nil)
        let multiple = try start(store)
        multiple.record(id: "a", kind: "mail_archive", result: result)
        multiple.record(id: "b", kind: "mail_archive", result: result)
        multiple.finish(.completed, summary: "Done")
        #expect(TaskFollowUp.archiveReport(in: store, now: time) == nil)
    }

    @Test func changedFileAndInvalidSavedCountsCannotSupplyAReport() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + "/history.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = ConversationStore(fileURL: url, now: { time })
        try await archive(store)
        let original = try String(contentsOf: url, encoding: .utf8)
        let invalid = original.replacingOccurrences(of: #""archived":3"#, with: #""archived":17"#)
        try #require(invalid != original)
        try invalid.write(to: url, atomically: true, encoding: .utf8)
        #expect(TaskFollowUp.archiveReport(in: store, now: time) == nil)
        #expect(store.failure == .changed)
        store.close()

        let reopened = ConversationStore(fileURL: url, now: { time })
        let note = try #require(reopened.selectedConversation?.entries.last?.taskNote)
        #expect(note.verifiedCount == 2 && !note.summary.contains("17 archived"))
        #expect(TaskFollowUp.archiveReport(in: reopened, now: time) == nil)
    }

    @Test func differentScopeAndUnrelatedQuestionsCannotUseReceipt() async throws {
        let (action, result) = try await receipt()
        let other = goal.replacingOccurrences(of: "Work", with: "Home")
        let kind = TaskFollowUp.recordedKind(for: action, goal: other, verified: result.verified)
        let store = ConversationStore(inMemory: true, now: { time })
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: other,
                                                 target: "com.apple.mail", mode: .drive))
        turn.record(id: action.id, kind: kind, result: result)
        turn.finish(.completed, summary: "Done")
        #expect(store.selectedConversation?.entries.last?.steps.last?.taskProgress?.mailArchiveCounts == nil)
        #expect(TaskFollowUp.archiveReport(in: store, now: time) == nil)
        #expect(TaskFollowUp("What exactly did you change?") == .changeReport)
        #expect(TaskFollowUp("What did you change?") == .changeReport)
        #expect(TaskFollowUp("What exactly did you change? Delete everything.") == nil)
    }

    @Test func typedQuestionShowsOnlyALocalReply() async throws {
        let suite = "MailArchiveReportTests." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ConversationStore(inMemory: true, now: { time })
        try await archive(store)
        let live = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: store)
        live.setHUDVisible(true)
        live.historyQueryNow = { time }
        let question = "What exactly did you change?"
        #expect(live.requiresLocalMemoryReply(question))
        #expect(!live.requiresLocalMemoryReply(question + " Archive all messages."))
        live.draft.editorText.wrappedValue = question
        let target = try #require(DesktopTarget(pid: 100_001, bundle: "com.apple.mail", window: nil))
        let chat = try #require(store.selectedConversation)
        let latest = try #require(chat.entries.last)
        live.draft.followUpReview = TaskFollowUpReview(request: .organizeYesterday, target: target,
            conversationID: chat.id, latestEntryID: latest.id, revision: try store.taskRevision(),
            mode: live.activeMode, expires: .now + .seconds(30))
        #expect(!live.submitDraft())
        #expect(live.draft.followUpReview != nil && live.statusLine != answer && !live.isRunning)
        live.clearSubmittedDraft()
        live.draft.editorText.wrappedValue = question
        try #require(live.submitDraft())
        #expect(live.statusLine == answer)
        live.draft.load("How do you know that?")
        try #require(live.submitDraft())
        #expect(live.answerProvenance.records == [.init(conversationID: chat.id, entryID: latest.id, date: latest.updatedAt)])
        #expect(live.statusLine.contains("saved task record dated"))
        #expect(!live.statusLine.contains("verified a result in the app"))
        #expect(!live.isRunning && live.grant == nil && live.currentTurn == nil && live.connection == nil)
        #expect(store.selectedConversation?.entries.count == 1)

        live.historyQueryNow = { time.addingTimeInterval(1_800) }
        live.draft.editorText.wrappedValue = question
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("couldn’t verify exact changes"))
        live.draft.load("How do you know that?")
        try #require(live.submitDraft())
        #expect(live.statusLine == AnswerProvenance().explanation)
        store.setPrivate(true)
        #expect(live.statusLine != answer)
        live.draft.editorText.wrappedValue = question
        try #require(live.submitDraft())
        #expect(live.statusLine != answer && !live.isRunning && live.grant == nil)
    }
}
