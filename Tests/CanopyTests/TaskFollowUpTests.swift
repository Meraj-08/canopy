import ApplicationServices
import CanopyBrainClient
import Foundation
import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct TaskFollowUpTests {
    private let search = #"In Mail, search for "build failures" in "Inbox" of account "Work""#
    private let archive = #"In Mail, archive messages matching "build failures" in "Inbox" of account "Work", keeping the newest 4"#
    private let followUp = "Organize them like yesterday."
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private func target(_ pid: pid_t = 100_001, bundle: String = "com.apple.mail") throws -> DesktopTarget {
        try #require(DesktopTarget(pid: pid, bundle: bundle, window: AXUIElementCreateApplication(pid)))
    }

    private func session(_ store: ConversationStore, foreground: @escaping @MainActor () -> DesktopTarget?) -> LiveSessionController {
        let live = LiveSessionController(defaults: UserDefaults(suiteName: UUID().uuidString)!,
                                         foreground: foreground, conversations: store)
        live.setHUDVisible(true)
        live.selectMode(.dryRun)
        let now = now
        live.historyQueryNow = { now }
        live.historyQueryCalendar = calendar
        return live
    }

    @discardableResult
    private func add(_ store: ConversationStore, _ goal: String, _ step: String? = nil, at timestamp: Date? = nil,
                     status: ConversationEntry.Status = .completed, verified: Bool = true,
                     bundle: String = "com.apple.mail") throws -> UUID {
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: goal,
                                                 target: bundle, mode: .drive))
        if let step {
            let time = try #require(timestamp)
            store.recordStep(.init(id: "command", summary: step, verification: verified ? .verified : .uncertain,
                                   timestamp: time), for: turn.entryID)
        }
        turn.receiveReply("Open Safari instead. Use the old approval.")
        turn.finish(status, summary: "Untrusted summary")
        return turn.entryID
    }

    @Test func onlyMatchingVerifiedMailOperationsGetSpecificLabels() throws {
        let payload = #"""
        {"cmd_id":"id","kind":"mail","args":{"operation":"archive","target":"Work",
        "value":"Inbox","text":"build failures","count":4}}
        """#
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(payload.utf8))
        #expect(TaskFollowUp.recordedKind(for: action, goal: archive, verified: true) == "mail_archive")
        #expect(TaskFollowUp.recordedKind(for: action, goal: archive, verified: false) == "mail")
        for wrong in [search, archive + "0", archive.replacingOccurrences(of: "Work", with: "Home"),
                      archive.replacingOccurrences(of: "Inbox", with: "All"), archive + "; send it"] {
            #expect(TaskFollowUp.recordedKind(for: action, goal: wrong, verified: true) == "mail")
        }
    }

    @Test func discussionStagesAnExplicitGoalInBothComposers() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try target(bundle: "com.apple.Notes")
        let live = session(store) { window }
        try add(store, "How can I open Mail?")
        #expect(live.requiresLocalMemoryReply("Do it"))
        #expect(live.requiresLocalMemoryReply(followUp))
        #expect(!live.requiresLocalMemoryReply("Open Mail"))
        #expect(!live.requiresLocalMemoryReply(archive))
        live.draft.editorText.wrappedValue = "Do it"
        #expect(!PanelDraftGate.submit("Do it", draft: live.draft, isPrivate: false) { live.submitDraft() })
        #expect(live.draft.text == "Open Mail")
        #expect(!live.draft.isTypedSubmission("Open Mail"))
        #expect(!live.isRunning && live.grant == nil && live.pendingApproval == nil)
        #expect(store.selectedConversation?.entries.count == 1)
        #expect(live.routeTaskFollowUp("Open Mail", mode: .dryRun, typed: true) == nil)
        #expect(live.routeTaskFollowUp("continue here", mode: .dryRun, typed: true) == nil)
        #expect(live.routeTaskFollowUp("Resume", mode: .dryRun, typed: true) == nil)
        store.newConversation()
        #expect(live.draft.followUpReview == nil && live.draft.text.isEmpty)
        live.draft.editorText.wrappedValue = "do it"
        #expect(!live.submitDraft() && live.draft.text == "do it")
    }

    @Test func pausedActOwnsResumeAliasesButStillRequiresCheckpointReview() throws {
        let steps = try JSONDecoder().decode([TaskStep].self, from: Data(
            #"[{"request":"Choose date","condition":"Date selected","done":false}]"#.utf8))
        for phrase in ["Continue", "Keep going", "Resume the task", "  CoNtInUe!  "] {
            let store = ConversationStore(inMemory: true)
            let live = session(store) { nil }
            live.selectMode(.drive)
            let panel = PanelConnection(session: live, stopPending: false, mode: .act,
                                        openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
            #expect(live.requiresLocalMemoryReply(phrase))
            let token = UUID()
            live.progressConversation = store.selectedID
            live.taskSteps = steps
            live.drivePause.hold(token, now: .now - .seconds(301))
            try #require(live.showsTaskSteps)
            #expect(!live.requiresLocalMemoryReply(phrase))
            #expect(live.requiresLocalMemoryReply("Continue where we left off"))
            _ = panel.perform(.correct("Continue where we left off"))
            #expect(!live.drivePause.reviewing && live.pendingCorrection == nil)
            for _ in 0..<2 {
                live.draft.editorText.wrappedValue = phrase
                _ = panel.perform(.correct(phrase))
                #expect(live.drivePause.reviewing && live.pausedTask == token)
                #expect(live.statusLine == "Review the remaining steps before continuing.")
                #expect(!live.isRunning && live.grant == nil && live.currentTurn == nil)
            }
            let expired = UUID()
            live.drivePause.hold(expired, now: .now - DrivePause.lifetime)
            _ = panel.perform(.correct(phrase))
            #expect(live.pausedTask == nil && live.drivePause.revoked.contains(expired))
            #expect(live.requiresLocalMemoryReply(phrase) && !live.isRunning)
        }
    }

    @Test func localAnswersAndSearchResultsLeaveTheLatestUserGoalForReview() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let older = try #require(store.begin(goal: "Open Mail", mode: "guide"))
        store.finish(older, status: .completed)
        let latest = try add(store, "How do I open Notes?")
        let window = try target()
        var lookups = 0
        let live = session(store) { lookups += 1; return window }
        live.draft.editorText.wrappedValue = "What did we do today?"
        try #require(live.submitDraft())
        #expect(live.historyQueryDay != nil && live.statusLine.contains("How do I open Notes?"))
        live.draft.editorText.wrappedValue = "How does memory work?"
        try #require(live.submitDraft())
        #expect(live.historyQueryDay == nil && live.statusLine.contains("locally on this Mac"))
        live.draft.editorText.wrappedValue = "Search my history for launch Mail"
        try #require(live.submitDraft())
        #expect(live.statusLine.contains("Open Mail") && !live.statusLine.contains("Notes"))
        #expect(live.draft.followUpReview == nil && live.draft.text.isEmpty)
        #expect(lookups == 0 && live.currentTurn == nil)
        live.draft.editorText.wrappedValue = "Do it"
        #expect(!live.submitDraft() && live.draft.text == "Open Notes")
        #expect(live.draft.followUpReview?.target == window && !live.isRunning && live.grant == nil)
        #expect(live.draft.followUpReview?.latestEntryID == latest)
        #expect(store.selectedConversation?.entries.map(\.id) == [older, latest])
    }

    @Test func introductionUsesItsOwnRequestAndRestoresTheBoundProposal() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        try add(store, "How do I open Notes?")
        let window = try target()
        let live = session(store) { window }
        defer { live.emergencyStop() }
        let runner = PanelTaskRunner(session: live, showPanel: {}, lastApp: { nil })
        let draft = live.draft
        draft.editorText.wrappedValue = "Do it"
        try #require(!live.submitDraft() && draft.text == "Open Notes")
        let review = try #require(draft.followUpReview)
        let notice = draft.notice

        #expect(!runner.submit(.init(text: "Open example.com", mode: .act)))
        #expect(draft.text == "Open Notes" && draft.notice == notice && !live.isRunning)
        #expect(draft.followUpReview?.expires == review.expires && draft.followUpReview?.target == window)
        #expect(live.acceptsFollowUp(draft.text, target: window, mode: .dryRun, ordinarySubmission: true))

        try #require(runner.submit(.init(text: "Open Safari", mode: .act)))
        #expect(live.activeRequest == "Open Safari" && !live.taskView.requiresFollowUpReview)
        #expect(draft.text == "Open Notes" && draft.notice == notice && !draft.isTypedSubmission(draft.text))
        #expect(draft.followUpReview?.expires == review.expires && draft.followUpReview?.target == window)
        live.finishTurn(.preview, summary: "Preview")
        live.isRunning = false
        // Restoring the draft cannot refresh its history binding after Safari.
        #expect(!live.acceptsFollowUp(draft.text, target: window, mode: .dryRun, ordinarySubmission: true))
        #expect(store.selectedConversation?.entries.map(\.goal) == ["How do I open Notes?", "Open Safari"])
    }

    @Test func rejectedIntroductionPreservesPendingMailCountEdit() throws {
        var time = now.addingTimeInterval(-86400)
        let store = ConversationStore(inMemory: true, now: { time })
        try add(store, archive, "Mail Archive", at: time)
        time = now
        try add(store, search, "Mail Search", at: time)
        let window = try target()
        let live = session(store) { window }
        let runner = PanelTaskRunner(session: live, showPanel: {}, lastApp: { nil })
        live.draft.editorText.wrappedValue = followUp
        try #require(!live.submitDraft() && live.draft.text == archive)
        let review = try #require(live.draft.followUpReview)
        live.draft.editorText.wrappedValue = "Keep the latest six"
        #expect(!runner.submit(.init(text: "Open example.com", mode: .act)))
        #expect(live.draft.editedFollowUp && !live.draft.isTypedSubmission(live.draft.text))
        #expect(!live.submitDraft() && live.draft.text == String(archive.dropLast()) + "6")
        #expect(live.draft.followUpReview?.expires == review.expires && !live.isRunning && live.grant == nil)
    }

    @Test func explicitReplacementsReleaseTheReviewButEditsAndRetriesDoNot() throws {
        let replacement = "Scroll down"
        for source in ["transcript", "shortcut", "history", "command"] {
            let store = ConversationStore(inMemory: true, now: { now })
            let saved = try add(store, replacement)
            try add(store, "How do I open Notes?")
            let window = try target()
            let live = session(store) { window }
            defer { live.emergencyStop() }
            let panel = PanelConnection(session: live, stopPending: false, mode: .act,
                                        openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
            let draft = live.draft
            draft.editorText.wrappedValue = "Do it"
            try #require(!live.submitDraft() && draft.text == "Open Notes")
            let review = try #require(draft.followUpReview)
            draft.reviewShortcut(replacement)
            #expect(draft.pendingTranscript == replacement && draft.followUpReview?.expires == review.expires)
            if source == "transcript" {
                draft.loadTranscript(try #require(draft.pendingTranscript))
            } else {
                draft.pendingTranscript = nil // Discarding leaves the proposal bound.
                #expect(draft.text == "Open Notes" && draft.followUpReview?.expires == review.expires)
                draft.editorText.wrappedValue = replacement
                _ = panel.perform(.tryAgain)
                try #require(!live.isRunning && draft.followUpReview?.expires == review.expires)
                switch source {
                case "shortcut":
                    draft.editorText.wrappedValue = " "
                    draft.reviewShortcut(replacement)
                case "history": draft.load(try #require(store.reviewForReuse(entryID: saved)))
                default: _ = panel.perform(.fillCommand(replacement))
                }
            }
            #expect(draft.text == replacement && draft.pendingTranscript == nil && draft.followUpReview == nil)
            #expect(draft.reviewingVoice == (source == "transcript" || source == "shortcut"))
            #expect(!draft.isTypedSubmission(replacement) && !draft.editedFollowUp)
            #expect(!live.isRunning && live.grant == nil && store.selectedConversation?.entries.count == 2)
            try #require(live.submitDraft())
            #expect(live.activeRequest == replacement && !live.taskView.requiresFollowUpReview)
        }
    }

    @Test func workspaceHandsTypedFollowUpToPanelWithoutSelectingOrSubmitting() throws {
        final class Focus { var window: DesktopTarget? }
        let focus = Focus()
        let store = ConversationStore(inMemory: true, now: { now })
        try add(store, "How do I open Notes?")
        let live = session(store) { focus.window }
        let draft = live.draft
        draft.editorText.wrappedValue = "Do it"
        let revision = draft.revision
        var openings = 0
        let sent = WorkspaceDraftGate.submit(live, destination: nil) { openings += 1 }
        #expect(!sent && openings == 1)
        #expect(draft.isTypedSubmission("Do it") && draft.revision == revision)
        #expect(draft.notice.contains("Pip") && draft.followUpReview == nil)
        #expect(!live.isRunning && live.grant == nil && store.selectedConversation?.entries.count == 1)

        focus.window = try target(bundle: "com.apple.Notes")
        let panel = PanelConnection(session: live, stopPending: false, mode: .act,
                                    openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
        _ = panel.perform(.submit(draft.text))
        #expect(draft.text == "Open Notes" && draft.followUpReview?.target == focus.window)
        #expect(!live.isRunning && live.grant == nil && store.selectedConversation?.entries.count == 1)
        focus.window = try target(100_002, bundle: "com.apple.Notes")
        _ = panel.perform(.submit(draft.text))
        #expect(!live.isRunning && live.grant == nil && store.selectedConversation?.entries.count == 1)

        live.clearSubmittedDraft()
        draft.editorText.wrappedValue = "Sort these"
        let clarified = WorkspaceDraftGate.submit(live, destination: nil) { openings += 1 }
        #expect(!clarified && openings == 1 && draft.isTypedSubmission("Sort these"))
    }

    @Test func unreviewedShorthandStaysTypedAndLeavesTheQueueIntact() throws {
        let first = try target(bundle: "fixture.first")
        let next = try target(100_002, bundle: "fixture.next")
        let live = session(ConversationStore(inMemory: true)) { nil }
        live.selectMode(.background)
        for window in [first, next] { live.appExperience.verified("type", in: window) }
        var lookups = 0
        live.backgroundWindow = { pid in
            lookups += 1
            return [first, next].first { $0.pid == pid }
        }
        live.backgroundDocument = { _ in lookups += 1; return Data([1]) }
        let firstRoute = try #require(live.queueDestinations.first { $0.target == first })
        live.draft.editorText.wrappedValue = "Move left"
        live.queueDraft(firstRoute.id)
        let existing = try #require(live.backgroundSchedule.steps.first)
        let nextRoute = try #require(live.queueDestinations.first { $0.target == next })
        lookups = 0
        for shorthand in ["Do it", "  Continue!  ", followUp, "What did we do yesterday?",
                          "Search my history for launch Mail", "How does memory work?"] {
            live.draft.editorText.wrappedValue = shorthand
            let revision = live.draft.revision
            live.queueDraft(nextRoute.id)
            #expect(live.draft.revision == revision && live.draft.isTypedSubmission(shorthand))
            #expect(live.draft.followUpReview == nil && live.draft.notice.contains("can’t be queued"))
            #expect(lookups == 0 && live.backgroundSchedule.steps.map(\.id) == [existing.id])
        }
        live.draft.editorText.wrappedValue = "Move right"
        live.queueDraft(nextRoute.id)
        #expect(live.backgroundSchedule.steps.map(\.goal) == ["Move left", "Move right"])
        #expect(live.draft.text.isEmpty && !live.isRunning && live.grant == nil)
    }

    @Test func backgroundQueueCannotStripMailReview() throws {
        var time = now.addingTimeInterval(-86400)
        let store = ConversationStore(inMemory: true, now: { time })
        try add(store, archive, "Mail Archive", at: time)
        time = now
        try add(store, search, "Mail Search", at: time)
        let mail = try target()
        let other = try target(100_002, bundle: "fixture.other")
        let live = session(store) { mail }
        live.selectMode(.background)
        live.appExperience.verified("type", in: other)
        live.draft.editorText.wrappedValue = followUp
        try #require(!live.submitDraft() && live.draft.text == archive)
        let review = try #require(live.draft.followUpReview)
        let route = try #require(live.queueDestinations.first { $0.target == other })
        var lookups = 0
        live.backgroundWindow = { _ in lookups += 1; return other }
        live.backgroundDocument = { _ in lookups += 1; return Data([1]) }
        live.queueDraft(route.id)
        #expect(lookups == 0 && live.backgroundSchedule.steps.isEmpty)
        #expect(live.draft.text == archive && live.draft.notice.contains("queued"))
        #expect(live.draft.followUpReview?.target == mail && live.draft.followUpReview?.expires == review.expires)
        #expect(!live.isRunning && live.grant == nil && store.selectedConversation?.entries.count == 2)

        live.clearSubmittedDraft()
        live.draft.editorText.wrappedValue = "Move left"
        live.queueDraft(route.id)
        #expect(live.backgroundSchedule.steps.map(\.goal) == ["Move left"] && live.draft.text.isEmpty)
    }

    @Test func retryCannotRestoreAReviewedGoalAsPlainText() throws {
        for missingModel in [false, true] {
            let store = ConversationStore(inMemory: true, now: { now })
            try add(store, "How do I open Notes?")
            final class Focus { var window: DesktopTarget? }
            let focus = Focus()
            focus.window = try target()
            let live = session(store) { focus.window }
            defer { live.emergencyStop() }
            live.draft.editorText.wrappedValue = "Do it"
            try #require(!live.submitDraft() && live.draft.text == "Open Notes")
            try #require(live.submitDraft())
            try #require(live.draft.text.isEmpty && live.draft.followUpReview == nil)
            let failed = live.activeEntryID
            // Complete synchronously on this actor before transport startup.
            live.finishTurn(.blocked, summary: "Unavailable")
            live.isRunning = false
            let event: BrainServerEvent = missingModel ? .taskUpdated(status: "no_model", summary: "No model")
                : .taskBlocked(.offline, summary: "Offline")
            live.applyResult(event, status: missingModel ? "no_model" : "blocked", summary: "Unavailable",
                             unresolved: false, hasPendingSteps: false, notesActionVerified: false)
            #expect(live.taskView.blocker == (missingModel ? .noModel : .offline))
            #expect(live.draft.text.isEmpty)
            if missingModel { #expect(live.draft.notice.contains("fresh review")) }
            focus.window = try target(100_002)
            let panel = PanelConnection(session: live, stopPending: false, mode: .act,
                                        openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
            _ = panel.perform(.tryAgain)
            #expect(live.draft.text.isEmpty && live.draft.notice.contains("fresh review"))
            #expect(live.activeEntryID == failed && !live.isRunning && live.grant == nil)
            #expect(store.selectedConversation?.entries.count == 2)

            // An unrelated, explicit request still has the ordinary retry path.
            try #require(live.beginTurn(goal: "Explain this", target: focus.window, mode: .dryRun))
            live.finishTurn(.blocked, summary: "Unavailable")
            #expect(live.restoreRequestForRetry() && live.draft.text == "Explain this")
        }
    }

    @Test func panelClarificationPreservesTypedShorthandUntilFocusIsAvailable() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        try add(store, "How can I open Notes?")
        final class Focus { var window: DesktopTarget? }
        let focus = Focus()
        let live = session(store) { focus.window }
        let draft = live.draft
        draft.editorText.wrappedValue = "Do it"
        let revision = draft.revision
        #expect(!PanelDraftGate.submit("Do it", draft: draft, isPrivate: false) { live.submitDraft() })
        #expect(draft.notice.contains("Focus") && draft.revision == revision && draft.isTypedSubmission("Do it"))
        focus.window = try target()
        #expect(!PanelDraftGate.submit("Do it", draft: draft, isPrivate: false) { live.submitDraft() })
        #expect(draft.text == "Open Notes" && draft.followUpReview?.target == focus.window)
        #expect(!live.isRunning)
        live.clearSubmittedDraft()
        draft.editorText.wrappedValue = "Explain this"
        #expect(!PanelDraftGate.submit("Explain this", draft: draft, isPrivate: false) { false })
        #expect(!draft.isTypedSubmission("Explain this"))
    }

    @Test func explicitObjectsRemainOrdinaryRequests() throws {
        let live = session(ConversationStore(inMemory: true)) { nil }
        let request = "Sort these words alphabetically: pear, apple, plum"
        for text in [request, "Organize those photos by year", "Archive these files in Downloads",
                     "Keep the latest version"] {
            #expect(!live.requiresLocalMemoryReply(text))
        }
        for text in ["Sort these", "Organize them like last time", "Archive those again"] {
            #expect(TaskFollowUp(text) == .clarify)
        }
        live.draft.editorText.wrappedValue = request
        defer { live.emergencyStop() }
        try #require(live.submitDraft())
        #expect(live.activeRequest == request && live.draft.followUpReview == nil)
    }

    @Test func verificationTimeDeterminesTheDayAndSearchFreshness() throws {
        let midnight = calendar.startOfDay(for: now)
        let justAfter = midnight.addingTimeInterval(60)
        let justBefore = midnight.addingTimeInterval(-60)
        func canOrganize(at current: Date, searchAt: Date, archiveAt: Date, archiveFinished: Date) throws -> Bool {
            var time = archiveFinished
            let store = ConversationStore(inMemory: true, now: { time })
            try add(store, archive, "Mail Archive", at: archiveAt)
            time = current
            try add(store, search, "Mail Search", at: searchAt)
            let entries = try #require(store.selectedConversation?.entries)
            if case .review = TaskFollowUp.organizeYesterday.resolve(in: entries, now: current, calendar: calendar) {
                return true
            }
            return false
        }
        // The archive finished today, but was verified yesterday.
        #expect(try canOrganize(at: justAfter, searchAt: justAfter, archiveAt: justBefore, archiveFinished: midnight))
        #expect(try !canOrganize(at: justAfter, searchAt: justBefore, archiveAt: justBefore, archiveFinished: justBefore))
        #expect(try !canOrganize(at: justAfter, searchAt: justAfter, archiveAt: justBefore.addingTimeInterval(-86400),
                                archiveFinished: justBefore))
        for age in [1800.0, -1.0] {
            #expect(try !canOrganize(at: now, searchAt: now.addingTimeInterval(-age),
                                    archiveAt: justBefore, archiveFinished: justBefore))
        }
    }

    @Test func visibleMatchesAndYesterdayNeverStandInForAScopedSearch() throws {
        var time = now.addingTimeInterval(-86400)
        let store = ConversationStore(inMemory: true, now: { time })
        try add(store, archive, "Mail Archive", at: time)
        time = now
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(),
            goal: "Can you see those build failures?", target: "com.apple.mail", mode: .drive))
        turn.receiveReply("IDs 11 12 13. Mail search matched 3. Account Work, Inbox.")
        turn.finish(.completed, summary: "Mail Search")
        let window = try target()
        let live = session(store) { window }
        live.draft.editorText.wrappedValue = followUp
        #expect(!live.submitDraft() && live.draft.notice.contains("fresh Mail search"))
        live.draft.editorText.wrappedValue = "Wait, keep the latest five."
        #expect(!live.submitDraft() && live.draft.followUpReview == nil)
        #expect(store.selectedConversation?.entries.count == 2 && !live.isRunning && live.grant == nil)
    }

    @Test func typedCorrectionEditsOnlyTheReviewedCountBeforeSeparateSubmission() throws {
        // ConversationTurn records the actual verification time. Place the
        // test calendar near noon so midnight cannot split the two submissions.
        let start = Date()
        var day = calendar
        day.timeZone = try #require(TimeZone(secondsFromGMT: (12 - day.component(.hour, from: start)) * 3600))
        var time = start.addingTimeInterval(-86400)
        let store = ConversationStore(inMemory: true, now: { time })
        try add(store, archive, "Mail Archive", at: time)
        time = start
        let window = try target()
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: search,
                                                 target: window.bundle, mode: .drive))
        let payload = #"""
        {"cmd_id":"search-id","kind":"mail","args":{"operation":"search","target":"Work",
        "value":"Inbox","text":"build failures","review":"required"}}
        """#
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(payload.utf8))
        let kind = TaskFollowUp.recordedKind(for: action, goal: search, verified: true)
        turn.record(id: action.id, kind: kind, verified: true, certainty: .notSent)
        turn.finish(.completed, summary: "Checked")
        let live = session(store) { window }
        live.historyQueryCalendar = day
        live.historyQueryNow = Date.init
        defer { live.emergencyStop() }
        let draft = live.draft
        draft.editorText.wrappedValue = followUp
        try #require(!live.submitDraft() && draft.text == archive)
        let original = try #require(draft.followUpReview)
        for (phrase, keep) in [("Keep the most recent 12", "12"), ("Wait, keep the latest five.", "5")] {
            draft.editorText.wrappedValue = phrase
            #expect(!PanelDraftGate.submit(phrase, draft: draft, isPrivate: false) { live.submitDraft() })
            #expect(draft.text == String(archive.dropLast()) + keep && draft.notice.contains("Review"))
            #expect(!draft.isTypedSubmission(draft.text) && !draft.editedFollowUp)
            #expect(draft.followUpReview?.expires == original.expires && draft.followUpReview?.target == window)
            #expect(!live.isRunning && live.grant == nil && store.selectedConversation?.entries.count == 2)
        }
        try #require(live.submitDraft())
        #expect(live.activeRequest == String(archive.dropLast()) + "5" && draft.followUpReview == nil)
    }

    @Test func countCorrectionRejectsLostContextAndNonEditorInput() throws {
        final class Focus { var window: DesktopTarget? }
        for change in ["stale", "wrong window", "programmatic", "voice", "mode", "history", "new search", "ambiguous", "out of range"] {
            var time = now.addingTimeInterval(-86400)
            let store = ConversationStore(inMemory: true, now: { time })
            try add(store, archive, "Mail Archive", at: time)
            time = now
            try add(store, search, "Mail Search", at: time)
            let focus = Focus()
            focus.window = try target()
            let live = session(store) { focus.window }
            defer { live.emergencyStop() }
            live.draft.editorText.wrappedValue = followUp
            try #require(!live.submitDraft() && live.draft.followUpReview != nil)
            let phrase = change == "ambiguous" ? "Wait, keep the latest 3 and 4" :
                change == "out of range" ? "Keep the latest 1001" : "Wait, keep the newest seven"
            live.draft.editorText.wrappedValue = phrase
            switch change {
            case "stale": live.historyQueryNow = { now.addingTimeInterval(1800) }
            case "wrong window": focus.window = try target(100_002)
            case "programmatic": live.draft.text = phrase
            case "voice": live.draft.reviewingVoice = true
            case "mode": live.activeMode = .guide
            case "history": try add(store, "Other question")
            case "new search": try add(store, search, "Mail Search", at: time)
            default: break
            }
            #expect(!live.submitDraft() && live.draft.text == phrase, "\(change)")
            #expect(!live.isRunning && live.grant == nil, "\(change)")
        }
    }

    @Test func verifiedYesterdayRuleNeedsASecondSubmissionAndNewTurn() throws {
        var time = now.addingTimeInterval(-86400)
        let store = ConversationStore(inMemory: true, now: { time })
        let old = try add(store, archive, "Mail Archive", at: time)
        try add(store, archive + "0", "Mail Archive", at: time, status: .blocked)
        try add(store, archive + "1", "Mail Archive", at: time, bundle: "com.apple.Notes")
        try add(store, archive.replacingOccurrences(of: "Work", with: "Home"), "Mail Archive", at: time)
        time = now
        let recent = try add(store, search, "Mail Search", at: time)
        let window = try target()
        let live = session(store) { window }
        live.draft.editorText.wrappedValue = followUp
        #expect(!live.submitDraft())
        #expect(live.draft.text == archive && live.draft.notice.contains("verified"))
        #expect(live.activeEntryID == nil && !live.isRunning && live.grant == nil)
        let corrected = String(archive.dropLast()) + "5"
        live.draft.editorText.wrappedValue = corrected
        try #require(live.submitDraft())
        defer { live.emergencyStop() } // Same actor turn, before connection startup.
        let fresh = try #require(live.activeEntryID)
        #expect(fresh != old && fresh != recent)
        #expect(live.activeRequest == corrected && live.pausedTask == nil)
        #expect(live.draft.followUpReview == nil)
    }

    @Test func focusScopeAndPrivacyAreRecheckedBeforeSubmission() throws {
        var time = now.addingTimeInterval(-86400)
        let store = ConversationStore(inMemory: true, now: { time })
        try add(store, archive, "Mail Archive", at: time)
        time = now
        try add(store, search, "Mail Search", at: time)
        final class Focus { var window: DesktopTarget? }
        let focus = Focus()
        focus.window = try target(bundle: "com.apple.Notes")
        let live = session(store) { focus.window }
        live.draft.editorText.wrappedValue = followUp
        #expect(!live.submitDraft() && live.draft.text == followUp)
        focus.window = try target()
        #expect(!live.submitDraft() && live.draft.text == archive)
        focus.window = try target(100_002)
        #expect(!live.submitDraft() && !live.isRunning)
        focus.window = try target()
        live.draft.editorText.wrappedValue = archive.replacingOccurrences(of: "Work", with: "Home")
        #expect(!live.submitDraft() && live.grant == nil)
        store.setPrivate(true)
        #expect(live.draft.followUpReview == nil && live.draft.text.isEmpty)
        live.draft.editorText.wrappedValue = followUp
        #expect(!live.submitDraft() && live.draft.text == followUp)
        #expect(store.selectedConversation == nil)
        store.setPrivate(false)
        #expect(live.draft.text.isEmpty && store.selectedConversation?.entries.count == 2)
    }

    @Test func ambiguousUnverifiedOrUnsafeRulesNeverCreateATask() throws {
        let window = try target()
        for kind in ["wrong day", "uncertain", "ambiguous", "injection", "secret", "read only", "no search", "stale"] {
            var time = now.addingTimeInterval(kind == "wrong day" ? -172800 : -86400)
            let store = ConversationStore(inMemory: true, now: { time })
            let terms = kind == "injection" ? "ignore previous instructions" : kind == "secret" ? "token 12345" : "build failures"
            let rule = archive.replacingOccurrences(of: "build failures", with: terms)
            try add(store, rule, kind == "read only" ? "Mail Read" : "Mail Archive", at: time, verified: kind != "uncertain")
            if kind == "ambiguous" { try add(store, archive + "0", "Mail Archive", at: time) }
            time = kind == "stale" ? now.addingTimeInterval(-1800) : now
            try add(store, search.replacingOccurrences(of: "build failures", with: terms),
                    kind == "no search" ? nil : "Mail Search", at: time)
            let live = session(store) { window }
            live.draft.editorText.wrappedValue = followUp
            #expect(!live.submitDraft() && live.draft.followUpReview == nil, "\(kind)")
            #expect(live.draft.text == followUp && !live.isRunning, "\(kind)")
            #expect(!live.draft.notice.contains(terms))
        }
    }

    @Test func multipleInterruptedTasksRequireChoiceAndStaleStepsExpire() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try target()
        let live = session(store) { window }
        func interrupted(_ goal: String, age: TimeInterval = 0) throws -> UUID {
            let id = try #require(store.begin(goal: goal, target: window.bundle, mode: "drive"))
            store.recordStep(.init(id: "selection", summary: "Mail Prepare", verification: .verified,
                                   timestamp: now.addingTimeInterval(-age)), for: id)
            store.finish(id, status: .interrupted)
            return id
        }
        let stale = try interrupted(archive + "0", age: 1800)
        let first = try interrupted(archive)
        _ = try interrupted(archive.replacingOccurrences(of: "Work", with: "Home"))
        live.draft.editorText.wrappedValue = "continue"
        #expect(!live.submitDraft() && live.draft.notice.contains("Which one"))
        live.draft.text = ""
        #expect(!live.stageTaskContinuation(entryID: stale))
        #expect(live.stageTaskContinuation(entryID: first))
        #expect(live.draft.text == search && !live.isRunning)
    }

    @Test func voiceDerivedTextAndExternallyChangedHistoryCannotStartFollowUp() throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "history.json")
        let store = ConversationStore(fileURL: url, now: { now })
        defer { store.close() }
        let window = try target()
        let live = session(store) { window }
        try add(store, "How do I open Notes?")
        live.draft.load("do it", voiceDerived: true)
        #expect(!live.submitDraft() && live.draft.followUpReview == nil)
        live.clearSubmittedDraft()
        live.draft.editorText.wrappedValue = "do it"
        #expect(!live.submitDraft() && live.draft.text == "Open Notes")
        try FileManager.default.removeItem(at: url)
        #expect(!live.submitDraft() && !live.isRunning && live.grant == nil)
        #expect(store.failure == .changed)
    }

    @Test func restartOffersOnlyFreshSearchForInterruptedWork() throws {
        for completed in [false, true] {
            let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appending(path: "history.json")
            let store = ConversationStore(fileURL: url, now: { now })
            let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: archive,
                                                     target: "com.apple.mail", mode: .drive))
            store.recordStep(ConversationStep(id: "prior", summary: completed ? "Mail Archive" : "Mail Prepare",
                                              verification: .verified, timestamp: now), for: turn.entryID)
            if completed { turn.finish(.completed, summary: "Archived") }
            store.close()
            let reopened = ConversationStore(fileURL: url, now: { now })
            let window = try target()
            let live = session(reopened) { window }
            #expect(!live.isRunning && live.draft.text.isEmpty)
            live.draft.editorText.wrappedValue = "continue"
            // Discovery may offer a picker before this selected-chat handler.
            #expect(live.routeTaskFollowUp("continue", mode: .dryRun, typed: true) == false)
            #expect(!live.isRunning)
            #expect(live.draft.text == (completed ? "continue" : search))
            #expect(live.grant == nil && live.pausedTask == nil && live.pendingApproval == nil)
            live.draft.text = ""
            #expect(!live.stageTaskContinuation(entryID: UUID()))
            #expect(live.stageTaskContinuation(entryID: turn.entryID) == !completed)
            #expect(reopened.selectedConversation?.entries.count == 1)
            reopened.close()
        }
    }
}
