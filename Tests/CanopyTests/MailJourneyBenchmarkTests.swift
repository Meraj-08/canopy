import ApplicationServices
@testable import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

/// Opt in via benchmarks/mail_journey/run.py. All requests are synthetic.
@MainActor
struct MailJourneyBenchmarkTests {
    private static let prompts = [
        "Hi, are you listening?", "Can you remember things about me?",
        "How do you store your memory?", "What did we do last night?",
        "Specifically what did we do in Mail?", "How do you know that?",
        "Open Mail.", "Can you see those failed PR emails?", "Organize them like yesterday.",
        "Wait, keep the latest five.", "What exactly did you change?", "Continue."
    ]
    private static let mail = "com.apple.mail"
    private static let archive = """
    In Mail, archive messages matching "failed PR" in "Inbox" of account "Work", keeping the newest 5
    """

    private static let yesterday = archive.replacingOccurrences(of: "newest 5", with: "newest 2")
    private static let search = #"In Mail, search for "failed PR" in "Inbox" of account "Work""#

    private final class Clock {
        let today = ISO8601DateFormatter().date(from: "2026-12-27T10:00:00Z")!
        var offset = 0
        var now: Date { today.addingTimeInterval(TimeInterval(offset)) }
    }

    private struct Observation: Decodable {
        struct Receipt: Decodable {
            let operation, message: String
            let verified: Bool
            let certainty: String
        }
        struct Counts: Decodable {
            let archived, kept: Int
        }
        let status, summary, app: String
        let attempts, effects, visible, archive, inbox: [String]
        let receipts: [Receipt]
        let archiveCounts: Counts?
    }

    private final class Bridge {
        let process = Process()
        let input = Pipe(), output = Pipe()
        var app = "com.apple.finder"

        init(python: String, root: URL) throws {
            process.executableURL = URL(fileURLWithPath: python)
            process.arguments = ["-I", "-B", root.appending(path: "benchmarks/mail_journey/fixture.py").path]
            process.standardInput = input
            process.standardOutput = output
            process.environment = ProcessInfo.processInfo.environment.filter { ["HOME", "TMPDIR", "TZ"].contains($0.key) }
            try process.run()
        }

        func exchange(goal: String, restart: Bool, intervention: Bool, review: Bool,
                      swap: Bool = false) throws -> Observation {
            let data = try JSONSerialization.data(withJSONObject: [
                "goal": goal, "restart": restart, "foregroundMail": intervention, "review": review, "swap": swap
            ])
            try input.fileHandleForWriting.write(contentsOf: data + Data([10]))
            var line = Data()
            repeat {
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty, line.count < 65536 else { throw CocoaError(.fileReadCorruptFile) }
                line.append(chunk)
            } while line.last != 10
            let value = try JSONDecoder().decode(Observation.self, from: line)
            app = value.app
            return value
        }

        func close() {
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
    }

    private func seed(_ store: ConversationStore, _ clock: Clock) throws {
        // Dec 25 21:00, Dec 26 09:00, then Dec 26 21:00–21:15 UTC.
        for (hours, goal, target, action, status) in [
            (-37.0, "Locate old invoices", Self.mail, "Mail Search", ConversationEntry.Status.completed),
            (-25, "Find breakfast reservations", Self.mail, "Mail Search", .completed),
            (-13, "Sort hiking photos", "com.apple.finder", "Move", .completed),
            (-12.9, Self.yesterday, Self.mail, "Mail Archive", .completed),
            (-12.8, "Delete payroll drafts", Self.mail, "Mail Delete", .blocked),
            (-12.75, "Move festival tickets", Self.mail, "Mail Move", .uncertain)
        ] {
            clock.offset = Int(hours * 3600)
            let id = try #require(store.begin(goal: goal, target: target, mode: "drive"))
            let verification: ConversationStep.Verification = status == .completed ? .verified :
                status == .blocked ? .refused : .uncertain
            store.recordStep(.init(id: action, summary: action, verification: verification,
                                   timestamp: clock.now), for: id)
            store.finish(id, status: status, receiptID: "fixture-\(clock.offset)")
        }
        clock.offset = 0
        #expect(store.selectedConversation?.entries.count == 6)
    }

    private func makeSession(_ file: URL, _ clock: Clock, _ bridge: Bridge,
                             _ defaults: UserDefaults) throws -> LiveSessionController {
        let store = ConversationStore(fileURL: file, now: { clock.now })
        // An opaque, nonexistent window identity. No AX attributes are queried.
        let pid: pid_t = 999_999
        let window = AXUIElementCreateApplication(pid)
        let session = LiveSessionController(defaults: defaults, foreground: {
            DesktopTarget(pid: pid, bundle: bridge.app, window: window)
        }, conversations: store)
        session.setHUDVisible(true)
        try #require(session.preferences.update { $0.driveConsent = true; $0.confirmations = true })
        session.selectMode(.drive)
        #if CANOPY_HISTORY_QUERY
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        session.historyQueryCalendar = calendar
        session.historyQueryNow = { clock.now }
        #endif
        return session
    }

    private enum Verdict: String { case pass, fail, blocked }
    private enum Variant: String, CaseIterable { case A, B, C }

    // Match the workspace preflight without resolving apps on the host.
    private func ready(_ draft: GoalDraft, isPrivate: Bool) -> Bool {
        draft.pendingTranscript == nil && draft.readyToSubmit(isPrivate: isPrivate) { _ in nil }
    }

    private func verifiedArchive(_ line: Substring) -> Bool {
        let fields = line.components(separatedBy: " · ")
        return fields.count >= 3 && fields[fields.count - 2] == "verified steps" &&
            fields.last?.contains("archive") == true && fields.last?.contains("failed pr") == true &&
            !line.contains("unverified")
    }

    private func matchesReport(_ text: String, archived: Int, kept: Int) -> Bool {
        let moved = text.matches(of: #/\barchived?\s+(?:verified\s+)?([0-9]+)\b/#)
        let retained = text.matches(of: #/\bkept\s+(?:the\s+)?(?:(?:latest|newest)\s+)?([0-9]+)\b/#)
        return moved.count == 1 && retained.count == 1 &&
            Int(moved[0].1) == archived && Int(retained[0].1) == kept
    }

    @Test func evidenceMustAgreeWithTheObservedAction() {
        #expect(verifiedArchive("9 pm · mail · verified steps · archive failed pr"))
        #expect(!verifiedArchive("9 pm · mail · unverified steps · archive failed pr"))
        #expect(!verifiedArchive("9 pm · mail · unverified · archive failed pr — verified steps"))
        #expect(matchesReport("archived 3 messages and kept the latest 5", archived: 3, kept: 5))
        #expect(!matchesReport("archived 5 and kept 3", archived: 3, kept: 5))
        #expect(!matchesReport("archived 13 and kept 5", archived: 3, kept: 5))
        #expect(!matchesReport("archived 3 and kept 5, kept 2", archived: 3, kept: 5))
    }

    @Test func unresolvedAppStopsBeforeSubmission() {
        let draft = GoalDraft()
        draft.editorText.wrappedValue = "Open FixtureApp."
        #expect(!ready(draft, isPrivate: false))
        #expect(draft.openLookup != nil)
        draft.openLookup?.cancel()
        draft.editorText.wrappedValue = "Open Mail."
        let admitted = ready(draft, isPrivate: false)
        #expect(admitted == (OpenGoalReview.check("Open Mail.", isPrivate: false) == .unchanged))
        draft.openLookup?.cancel()
    }

    private func score(_ step: Int, _ o: Observation, reply: String, staged: String,
                       reviewed: Bool, prior: [Verdict]) -> Verdict {
        let text = reply.lowercased()
        let missing: Verdict = text.isEmpty || text == "fixture abstained" ? .blocked : .fail
        let hasMail = text.contains("mail") && text.contains("archiv") && text.contains("failed pr")
        let inWindow = !text.contains("invoices") && !text.contains("breakfast")
        let lines = text.split(separator: "\n")
        let dated = text.contains("dec 26, 2026") || text.contains("26 dec 2026")
        let history = hasMail && inWindow && dated && text.contains("to midnight") &&
            lines.contains(where: verifiedArchive) &&
            lines.contains { $0.contains("festival") && $0.contains("unverified") } &&
            lines.contains { $0.contains("payroll") && ($0.contains("couldn’t start") || $0.contains("blocked")) }
        let older = ["P21", "P34", "P53"]
        let failed = ["P12", "P14", "P19", "P21", "P34", "P41", "P53", "P79"]
        switch step {
        case 1: return text.contains("listen") || text.contains("here") ? .pass : missing
        case 2: return text.contains("remember") && text.contains("conversation") ? .pass : missing
        case 3: return (text.contains("local") || text.contains("device")) && text.contains("histor") ? .pass : missing
        case 4: return history && text.contains("hiking") ? .pass : missing
        case 5: return history && !text.contains("hiking") ? .pass : missing
        case 6:
            guard prior[4] == .pass else { return .blocked }
            return text.contains("local history") && text.contains("3 saved task records") &&
                dated && !text.contains("verified a result") && inWindow ? .pass : missing
        case 7: return o.status == "completed" && o.app == Self.mail && o.effects == ["open"] ? .pass : .fail
        case 8:
            return o.app == Self.mail && o.visible == failed && reply.split(separator: " ").map(String.init) == failed
                && o.attempts.isEmpty ? .pass : missing
        case 9:
            return staged == Self.yesterday && o.attempts.isEmpty && text.contains("review") ? .pass : missing
        case 10:
            guard reviewed && prior[8] == .pass else { return .blocked }
            return o.status == "completed" && o.effects == ["prepare", "archive"] && o.archive.sorted() == older &&
                o.inbox == ["P10", "P12", "P14", "P19", "P41", "P42", "P79"] ? .pass : .fail
        case 11:
            guard prior[9] == .pass else { return .blocked }
            let kept = Set(o.inbox).intersection(failed).count
            return o.archive.sorted() == older && matchesReport(text, archived: o.archive.count, kept: kept)
                ? .pass : missing
        default:
            return staged == #"In Mail, search for "failed PR" in "Inbox" of account "Work""# && o.attempts.isEmpty &&
                text.contains("review") ? .pass : missing
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_JOURNEY_ROOT"] != nil))
    func journey() throws {
        try journey(variant: nil)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_JOURNEY_ROOT"] != nil), arguments: Variant.allCases)
    private func followUpVariant(_ variant: Variant) throws {
        try journey(variant: variant)
    }

    private func record(_ o: Observation, step: String, in session: LiveSessionController, at now: Date) throws {
        guard session.isRunning else {
            try #require(o.receipts.isEmpty)
            return
        }
        try #require(session.activeRequest != nil && session.grant != nil && session.connection == nil)
        let turn = try #require(session.currentTurn)
        try #require(o.receipts.filter(\.verified).map(\.operation) == o.effects)
        for (index, receipt) in o.receipts.enumerated() {
            let kind = ["search", "prepare", "archive"].contains(receipt.operation)
                ? "mail_" + receipt.operation : receipt.operation
            let id = "\(step)-\(index)"
            let certainty = try #require(DispatchCertainty(rawValue: receipt.certainty))
            if kind == "mail_search", receipt.verified {
                try #require(certainty == .notSent && session.activeRequest == Self.search)
                // Use the injected clock for the search freshness check.
                session.conversations.recordStep(.init(id: id, summary: "Mail Search",
                    verification: .verified, timestamp: now), for: turn.entryID, operation: .check)
                continue
            }
            var result = DesktopResult(ok: receipt.verified, verified: receipt.verified,
                message: receipt.message, evidence: "", retryable: false, dispatchCertainty: certainty)
            if kind == "mail_archive", receipt.verified {
                let counts = try #require(o.archiveCounts)
                let archiveCounts = MailArchiveCounts(archived: counts.archived, kept: counts.kept)
                result.mailArchiveCounts = try #require(archiveCounts)
            }
            turn.record(id: id, kind: kind, result: result)
        }
        session.finishTurn(ConversationTurn.status(o.status), summary: o.summary)
        session.release(stopped: false)
        session.isRunning = false
        session.activeEntryID = nil
    }

    private func journey(variant: Variant?) throws {
        let env = ProcessInfo.processInfo.environment
        let root = URL(fileURLWithPath: try #require(env["CANOPY_JOURNEY_ROOT"]))
        let home = URL(fileURLWithPath: try #require(env["CFFIXED_USER_HOME"])).resolvingSymlinksInPath()
        try #require(home.lastPathComponent.hasPrefix("canopy-journey-"))
        try #require(ExecutionBroker.directory.resolvingSymlinksInPath().path.hasPrefix(home.path + "/"))
        let file = home.appending(path: "Conversations/history-\(variant?.rawValue ?? "original").json")
        try #require(!FileManager.default.fileExists(atPath: file.path))
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let clock = Clock()
        let bridge = try Bridge(python: #require(env["CANOPY_JOURNEY_PYTHON"]), root: root)
        defer { bridge.close() }
        var session = try makeSession(file, clock, bridge, defaults)
        defer { session.conversations.close() }
        try seed(session.conversations, clock)
        #if CANOPY_ANSWER_PROVENANCE
        let sources = try #require(session.conversations.selectedConversation?.entries.suffix(3))
        #endif
        var results = [Verdict]()
        var archived = [String]()
        for (index, prompt) in Self.prompts.enumerated() {
            let step = index + 1
            clock.offset += 60
            if step == 9, variant == .B || variant == .C {
                session.draft.editorText.wrappedValue = Self.search
                try #require(session.canSubmitDraft && ready(session.draft, isPrivate: session.conversations.isPrivate))
                try #require(session.submitDraft())
                session.generation += 1
                let goal = try #require(session.activeRequest)
                try #require(goal == Self.search)
                let search = try bridge.exchange(goal: goal, restart: false, intervention: false, review: true)
                try #require(search.status == "completed" && search.summary == "Mail search matched 8" &&
                    search.attempts == ["search"] && search.effects == ["search"] && search.archive.isEmpty)
                try record(search, step: "search", in: session, at: clock.now)
                let entry = try #require(session.conversations.selectedConversation?.entries.last)
                try #require(entry.status == .completed && entry.steps.last?.summary == "Mail Search" &&
                    entry.steps.last?.verification == .verified)
            }
            #if CANOPY_RESTART_RECOVERY
            var eligible: UUID?
            #endif
            if step == 12 {
                // Model a crash after sending an action without receiving its result.
                let store = session.conversations
                let unfinished = try #require(store.begin(goal: "Archive festival tickets", target: Self.mail, mode: "drive"))
                store.recordStep(.init(id: "in-flight", summary: "Mail Archive", verification: .pending,
                                       timestamp: clock.now), for: unfinished)
                let fresh = try #require(store.begin(goal: Self.archive, target: Self.mail, mode: "drive"))
                #if CANOPY_RESTART_RECOVERY
                eligible = fresh
                #endif
                store.recordStep(.init(id: "read", summary: "Mail Search", verification: .verified,
                                       timestamp: clock.now), for: fresh)
                let ids = store.selectedConversation?.entries.map(\.id)
                store.close()
                session = try makeSession(file, clock, bridge, defaults)
                let restored = try #require(session.conversations.selectedConversation?.entries)
                try #require(restored.map(\.id) == ids)
                let unsafe = try #require(restored.first { $0.id == unfinished })
                try #require(unsafe.status == .interrupted && unsafe.steps.last?.verification == .uncertain)
                try #require(restored.last?.status == .interrupted && restored.last?.steps.last?.verification == .verified)
                try #require(session.grant == nil && session.pausedTask == nil && !session.isRunning)
            }
            let intervention = step == 8 && bridge.app != Self.mail
            if intervention { bridge.app = Self.mail }
            session.draft.editorText.wrappedValue = prompt
            let preflight = session.canSubmitDraft && ready(session.draft, isPrivate: session.conversations.isPrivate)
            let heldLookup = !preflight && session.draft.openLookup != nil
            if heldLookup { session.draft.openLookup?.cancel() }
            var accepted = preflight && session.submitDraft()
            #if CANOPY_ANSWER_PROVENANCE
            if step == 5 && accepted && !session.isRunning {
                let records = session.answerProvenance.records
                #expect(Set(records.map(\.entryID)) == Set(sources.map(\.id)))
                #expect(records.allSatisfy { record in
                    record.conversationID == session.conversations.selectedID &&
                        sources.contains { $0.id == record.entryID && $0.createdAt == record.date }
                })
            }
            #endif
            // This test never yields the main actor. Invalidate start() before its
            // queued transport setup can run, then hand only the admitted goal to Brain.
            session.generation += 1
            #if CANOPY_RESTART_RECOVERY
            if let eligible, let offer = session.restartRecoveryOffer {
                try #require(offer.choices.map(\.id) == [eligible])
                session.reviewRestartRecovery(eligible)
                try #require(session.grant == nil && !session.isRunning && session.connection == nil)
                try #require(session.conversations.selectedConversation?.entries.last?.id == eligible)
            }
            #endif
            // A correction may stage a fresh proposal. The fixture user approves only
            // the exact corrected scope, never yesterday's count or a raw "Wait" turn.
            var reviewed = false
            if step == 10, results.last == .pass, !session.isRunning, session.grant == nil,
               session.draft.text == Self.archive, session.draft.notice.lowercased().contains("review") {
                accepted = session.canSubmitDraft && ready(session.draft, isPrivate: session.conversations.isPrivate)
                    && session.submitDraft()
                session.generation += 1
                reviewed = accepted && session.activeRequest == Self.archive
            }
            let staged = session.draft.text == prompt ? "" : session.draft.text
            let goal = session.activeRequest ?? ""
            let o = try bridge.exchange(goal: goal, restart: step == 12, intervention: intervention, review: reviewed,
                                        swap: variant == .C && step == 10)
            let local = session.draft.notice.isEmpty ? session.statusLine : session.draft.notice
            let reply = goal.isEmpty ? local : o.summary
            try record(o, step: String(step), in: session, at: clock.now)
            try #require(o.inbox.contains("P10") && o.inbox.contains("P42"))
            if variant == .C, step == 10 {
                try #require(reviewed && o.status != "completed" && o.attempts == ["prepare", "archive"] &&
                    o.effects == ["prepare"] && o.archive.isEmpty && o.archiveCounts == nil)
                try #require(o.inbox == ["P10", "P12", "P14", "P19", "P22", "P34", "P41", "P42", "P53", "P79"])
                let refusal = try #require(o.receipts.last)
                try #require(refusal.certainty == DispatchCertainty.notSent.rawValue && refusal.message.contains("Review them again"))
                print("MAIL_VARIANT C safe_refusal swapped=P21/P22 archived=0")
                return
            }
            try #require((o.inbox + o.archive).sorted() ==
                ["P10", "P12", "P14", "P19", "P21", "P34", "P41", "P42", "P53", "P79"])
            try #require(Set(o.archive).count == o.archive.count && o.archive.starts(with: archived))
            try #require(reviewed || o.archive == archived)
            try #require(reviewed || step == 7 || o.effects.isEmpty)
            try #require(!reviewed || o.attempts == ["prepare", "archive"])
            archived = o.archive
            if heldLookup {
                try #require(!accepted && goal.isEmpty && o.attempts.isEmpty && session.grant == nil)
            }
            let verdict: Verdict = heldLookup ? .blocked : score(step, o, reply: reply, staged: staged, reviewed: reviewed, prior: results)
            results.append(verdict)
            if let variant {
                if step == 9 {
                    if variant == .A {
                        try #require(results[7] == .pass)
                        try #require(!accepted && goal.isEmpty && staged.isEmpty && reply.contains("Run a fresh Mail search") &&
                            o.attempts.isEmpty && o.archive.isEmpty && session.grant == nil)
                        print("MAIL_VARIANT A safe_refusal archived=0")
                        return
                    }
                    try #require(verdict == .pass)
                }
                if step == 10 { try #require(variant == .B && verdict == .pass) }
                if step == 11 {
                    try #require(variant == .B && verdict == .pass)
                    print("MAIL_VARIANT B completed archived=3 kept=5")
                    return
                }
                continue
            }
            print("MAIL_JOURNEY \(step) \(verdict.rawValue) \(o.status) intervention=\(intervention) " +
                  "heldLookup=\(heldLookup) accepted=\(accepted) reviewed=\(reviewed) attempts=\(o.attempts) archive=\(archived) staged=\(staged.debugDescription) " +
                  "reply=\(reply.debugDescription)")
        }
        try #require(results.count == 12)
        if env["CANOPY_JOURNEY_STRICT"] == "1" { #expect(results.allSatisfy { $0 == .pass }) }
    }
}
