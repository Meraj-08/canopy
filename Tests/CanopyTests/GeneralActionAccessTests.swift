import ApplicationServices
import Foundation
@testable import CanopyBrainClient
import Testing
@testable import Canopy

@MainActor
struct GeneralActionAccessTests {
    private final class Wait: ApprovalWait {
        var completion: (@MainActor (Bool) -> Void)?
        var waiting: Bool { completion != nil }
        func cancel() { completion = nil }
        func allow(deadline: ContinuousClock.Instant, reply: @escaping @MainActor (Bool) -> Void) {
            completion = reply
        }
    }

    @Test func driveOnlyResumesAfterRest() {
        let wait = Wait()
        var replies: [Bool] = []
        func answer(_ value: ApprovalAnswer, _ pointer: Wait?, deadline: ContinuousClock.Instant = .now + .seconds(10)) {
            EditReviewPanel.resolve(value, pointer: pointer, requiresRest: true, deadline: deadline) { replies.append($0) }
        }
        answer(.allowed, nil)
        answer(.declined, wait)
        answer(.withdrawn, wait)
        answer(.expired, wait)
        answer(.allowed, wait, deadline: .now - .seconds(1))
        #expect(replies == Array(repeating: false, count: 5) && !wait.waiting)
        replies.removeAll()
        answer(.allowed, wait)
        #expect(replies.isEmpty && wait.waiting)
        wait.cancel()
        wait.completion?(true)
        #expect(replies.isEmpty)
        answer(.allowed, wait)
        wait.completion?(false)
        answer(.allowed, wait)
        wait.completion?(true)
        #expect(replies == [false, true])
    }

    @Test func draftDeclineNeedsExplicitCurrentAnswerAndCleanUnsentResult() throws {
        let json = #"{"cmd_id":"draft","kind":"type","args":{"text":"AmBeR","expect":"new_document","review":"required"}}"#
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(json.utf8))
        let refusal = DesktopResult.refused("Review ended")
        var declined: DesktopAction?
        func answer(_ value: ApprovalAnswer, deadline: ContinuousClock.Instant = .now + .seconds(10)) {
            EditReviewPanel.resolve(value, pointer: nil, requiresRest: true, deadline: deadline,
                                    onDecline: { declined = action }) { allowed in
                #expect(!allowed)
            }
        }
        answer(.withdrawn)
        answer(.expired)
        answer(.allowed)
        answer(.declined, deadline: .now - .seconds(1))
        #expect(declined == nil)
        #expect(refusal.wire(id: action.id, declinedDraft: declined)["decision"] == nil)
        answer(.declined)
        #expect(refusal.wire(id: action.id, declinedDraft: declined)["decision"] as? String == "draft_declined")
        #expect(refusal.wire(id: "other", declinedDraft: declined)["decision"] == nil)
        var approved = refusal
        approved.approved = true
        for unsafe in [approved, .pictureChanged, .failure("Unknown"), .success("Written")] {
            #expect(unsafe.wire(id: action.id, declinedDraft: declined)["decision"] == nil)
        }
    }

    @Test func everyMissingConditionDisablesGeneralActions() {
        let access = GeneralActionAccess(drive: true, consent: true, localOwner: true, localTurn: true,
                                         localPlanner: true, unpaired: true, monitor: true, risk: true,
                                         approvals: true, outsideLesson: true, outsideWatch: true)
        #expect(access.allowed)
        #expect(access.sessionAllowed)
        var media = access
        media.localTurn = false
        #expect(media.sessionAllowed)
        #expect(!media.allowed)
        #expect(media.reuse(general: true) == .idle)
        #expect(media.reuse(general: false) == .idle)
        #expect(access.reuse(general: false) == .limited)
        #expect(access.reuse(general: true) == .ready)
        var revoked = access
        revoked.consent = false
        #expect(!revoked.sessionAllowed)
        #expect(revoked.reuse(general: true) == .stop)
        #expect(DesktopActionExecutor.generalRiskReady)
        let required: [WritableKeyPath<GeneralActionAccess, Bool>] = [
            \.drive, \.consent, \.localOwner, \.localSession, \.localTurn, \.localPlanner, \.unpaired,
            \.monitor, \.risk, \.approvals, \.outsideLesson, \.outsideWatch
        ]
        for condition in required {
            var missing = access
            missing[keyPath: condition] = false
            #expect(!missing.allowed)
            if condition != \.localTurn {
                #expect(!missing.sessionAllowed)
            }
        }
    }

    @Test func nativeCardPreservesTheFullTargetAndPressPosition() throws {
        let name = String(repeating: "Long name ", count: 50) + "Send"
        let request = ActionConfirmation(app: "Editor", title: "Press?", detail: "Draft",
            reason: "This may send or publish something.", place: "Second row",
            mark: CGRect(x: 10, y: 10, width: 90, height: 30), controlName: name,
            counted: true, index: 2, total: 4)
        let card = try #require(ApprovalCard.native(request))
        #expect(card.cannotBeUndone && card.press?.place == "2 of 4")
        #expect(card.control?.name == name && card.control?.row == "Second row")
        var unmarked = request
        unmarked.mark = nil
        #expect(ApprovalCard.native(unmarked) == nil)
    }

    @Test func linkAddressIsSeparateAndComplete() throws {
        let address = "https://example.org/" + String(repeating: "long/", count: 80) + "end"
        var request = ActionConfirmation(app: "Browser", title: "Follow?", detail: "News",
            reason: "Check the link.", isLink: true, address: address)
        let card = try #require(ApprovalCard.native(request))
        #expect(card.window == "News" && card.address == .known(address))
        request.address = nil
        #expect(ApprovalCard.native(request)?.address == .unreadable)
    }

    @Test func replacementCardShowsBothValues() throws {
        let request = ActionConfirmation(app: "Editor", title: "Replace?", detail: "Draft",
            reason: "This replaces existing text.", text: "new", controlName: "Field", before: "old")
        let card = try #require(ApprovalCard.native(request))
        #expect(card.situation == .replace(before: "old", after: "new"))
        #expect(card.warnings.contains(ApprovalCard.othersMaySee))
    }

    @Test func nativeCardMapsStepListsAndRenames() throws {
        let listReq = ActionConfirmation(
            app: "Reminders", title: "Do these 2 steps?", detail: "Errands",
            reason: "Others may see this text as soon as it is typed.",
            steps: [
                .init(action: .press("New Reminder"), app: "Reminders", window: "Errands"),
                .init(action: .type("Buy soap", into: "Title", isFromRequest: true, isPrivate: false),
                      app: "Reminders", window: "Errands")
            ]
        )
        let listCard = try #require(ApprovalCard.native(listReq))
        if case .steps(let list) = listCard.situation {
            #expect(list.steps.count == 2)
        } else {
            Issue.record("Expected steps card")
        }
        #expect(listCard.warnings.contains(ApprovalCard.othersMaySee))

        let renameReq = ActionConfirmation(
            app: "Finder", title: "Rename “plan.txt” to “trip.txt”?", detail: "Work",
            reason: "This renames an existing file.",
            renameFrom: "plan.txt", renameTo: "trip.txt"
        )
        let renameCard = try #require(ApprovalCard.native(renameReq))
        #expect(renameCard.situation == .rename(from: "plan.txt", to: "trip.txt"))
        #expect(renameCard.title == "Rename “plan.txt” to “trip.txt”?")
    }

    @Test(arguments: [true, false])
    func mediaFirstDriveKeepsGeneralSessionAndSharedWindow(screenFirst: Bool) throws {
        let domain = "MediaOrder." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.activeMode = .drive
        let general = DesktopActionExecutor(ownerToken: "fixture")
        general.generalActions = true
        session.executor = general
        let first: GeneralActionAccess.Media = screenFirst ? .screen : .microphone
        session.isRunning = true
        session.prepareForTeaching(startingMedia: first)
        #expect(session.executor === general)
        session.isRunning = false
        session.prepareForTeaching(startingMedia: first)
        #expect(session.executor === general)

        let generation = session.generation
        let target = try #require(DesktopTarget(pid: 100_001, bundle: "test.fixture",
                                               window: AXUIElementCreateApplication(100_001)))
        let stream = WindowFrameStream(target: target, authorized: { false }, lostConsent: {})
        func selectScreen() {
            session.windowStream = stream
            session.screenCaptureEnabled = true
        }
        if screenFirst { selectScreen() } else { session.micEnabled = true }
        session.prepareForTeaching(startingMedia: screenFirst ? .microphone : .screen)
        if screenFirst { session.micEnabled = true } else { selectScreen() }
        #expect(session.executor === general && session.generation == generation)
        #expect(session.micEnabled && session.screenCaptureEnabled && session.windowStream === stream)
        session.setScreenCaptureEnabled(false)
        #expect(!session.screenCaptureEnabled && session.windowStream == nil && session.micEnabled)
        session.micEnabled = false
    }

    @Test(arguments: [true, false])
    func mediaFirstNegotiationAllowsGeneralDriveWhenATypedTurnJoins(turnBeforeAttempt: Bool) async throws {
        let domain = "MediaStartup." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        // ConversationStore leases the parent folder, so parallel cases need separate directories.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        let file = directory.appendingPathComponent("history.json")
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: directory)
        }
        let target = try #require(DesktopTarget(pid: 100_001, bundle: "test.fixture",
                                               window: AXUIElementCreateApplication(100_001)))
        let session = LiveSessionController(defaults: defaults, foreground: { target },
                                            conversations: ConversationStore(fileURL: file))
        session.activeMode = .drive
        let previous = DesktopActionExecutor(ownerToken: "fixture")
        previous.generalActions = true
        session.executor = previous
        session.prepareForTeaching(startingMedia: .screen)
        let stream = WindowFrameStream(target: target, authorized: { false }, lostConsent: {})
        session.windowStream = stream
        session.screenCaptureEnabled = true
        func join() throws {
            let started = session.beginTurn(goal: "Show the toolbar", target: target, mode: .drive)
            try #require(started)
        }
        if turnBeforeAttempt { try join() }
        var pending = session.initialNegotiation()
        await Task.yield()
        if !turnBeforeAttempt { try join() }
        #expect(pending.mediaFirst && !pending.limited)
        let retry = pending.retryLimited(requested: true, admitted: true)
        #expect(!retry && !pending.limited)
        let executor = DesktopActionExecutor(ownerToken: "new")
        executor.generalActions = !pending.limited
        session.executor = executor
        session.finishTurn(.completed, summary: "Toolbar visible")
        session.prepareForTeaching(startingMedia: .microphone)
        #expect(session.executor === executor && executor.generalActions)
        #expect(session.screenCaptureEnabled && session.windowStream === stream)
        session.setScreenCaptureEnabled(false)
        #expect(!session.screenCaptureEnabled && session.windowStream == nil)
    }

    @Test func onlyExplicitLessonGoalsRetireGeneralDriveConnection() {
        func reconnect(_ general: Bool, _ listening: Bool, _ goal: String, idle: Bool = true) -> Bool {
            GeneralActionAccess.needsTeachingConnection(idle: idle, general: general, startingMedia: listening ? .microphone : nil, goal: goal)
        }
        #expect(!reconnect(true, true, "", idle: false))
        #expect(!reconnect(true, false, "Teach me how to show the sidebar", idle: false))
        #expect(!reconnect(true, true, ""))
        #expect(!reconnect(false, true, ""))
        #expect(!reconnect(true, false, "Show the sidebar"))
        #expect(reconnect(true, false, "Teach me how to show the sidebar"))
        #expect(!reconnect(false, false, "Teach me how to show the sidebar"))
    }

    @Test func liveCorrectionGrammarRoutesOnlyExplicitControls() {
        func parse(_ text: String) -> LiveCorrectionCommand? {
            LiveCorrectionCommand(text, recognizesCorrection: LiveSessionController.isMidTaskCorrection)
        }
        #expect(parse("Canopy, resume.") == .resume)
        #expect(parse("Hold on") == .pause)
        #expect(parse("Canopy, रुको") == .stop)
        #expect(parse("redirect to draw a blue triangle") == .revise("Instead, draw a blue triangle"))
        #expect(parse("Actually make it blue") == .revise("Actually make it blue"))
        #expect(parse("Type stop here") == nil)
        #expect(parse("I’ll resume after lunch") == nil)
    }

    @Test func midTaskCorrectionsAcceptEnglishHindiAndHinglish() {
        for text in [
            "Actually, use Friday",
            "Actually use Friday",
            "Instead, use Monday",
            "Darasal, Friday wala kar do",
            "Darasal Friday kar do",
            "Nahi, Friday use karo",
            "Nahin, Monday kar do",
            "दरअसल, शुक्रवार वाला कर दो",
            "नहीं, शुक्रवार कर दो",
            "Actually, type \"Friday\" instead",
        ] {
            #expect(LiveSessionController.isMidTaskCorrection(text), "Expected correction: \(text)")
        }
        for text in ["", "Resume", "Open Safari", "Nahi", "Darasal aaj mausam accha hai",
                     "Open another tab", "Select the next row", "use the other document",
                     "Wait, keep the latest five.", "wait use the other document",
                     "मत रुको", "mat ruko", "\"use the other document\"", "Wait for the download",
                     "Safari थोड़ा ऊपर करो"] {
            #expect(!LiveSessionController.isMidTaskCorrection(text), "Did not expect correction: \(text)")
        }
    }

    #if DEBUG
    @Test(arguments: ["Darasal, Friday wala kar do", "दरअसल, शुक्रवार वाला कर दो", "Nahi, Friday kar do"])
    func pausedDriveTaskStagesHindiAndHinglishCorrections(_ correction: String) throws {
        let domain = "CorrectionStage." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: file)
        }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(fileURL: file))
        session.setHUDVisible(true)
        session.activeMode = .drive
        let steps = try JSONDecoder().decode([TaskStep].self, from: Data(
            #"[{"request":"type \"Thursday\"","condition":"Date entered","done":false}]"#.utf8))
        session.seedPausedRequestForTesting(UUID(), steps: steps, correction: nil)
        #expect(session.sendCommand(correction, mode: .drive))
        #expect(session.pendingCorrection == correction)
        #expect(session.statusLine == "Change staged. Type Resume to continue.")
    }
    #endif

    @Test func driveLessonsRequireTheLimitedTeachingConnection() {
        for goal in ["Pip, teach me how to show the sidebar and toolbar in Finder",
                     "Canopy: please teach me how to remove the background in Photoshop",
                     "Actually, walk me through showing the ruler", "show me how to hide the toolbar",
                     "  GUIDE   me through opening the inspector"] {
            #expect(GeneralActionAccess.startsLesson(goal))
        }
        #expect(!GeneralActionAccess.startsLesson("Show the sidebar in Finder"))
        #expect(!GeneralActionAccess.startsLesson("Type teach me in the document"))
    }

    @Test func postHandshakeAdmissionWithLocalTurnFalseKeepsGeneralActionsAndStaysIdle() {
        var access = GeneralActionAccess(drive: true, consent: true, localOwner: true, localTurn: false,
                                         localPlanner: true, unpaired: true, monitor: true, risk: true,
                                         approvals: true, outsideLesson: true, outsideWatch: true)
        var negotiation = GeneralActionNegotiation(mediaFirst: true)
        let requested = !negotiation.limited && access.sessionAllowed
        #expect(requested)
        #expect(!access.allowed)
        let admitted = DesktopActionExecutor.allowsGeneralActions(
            requested: requested && access.sessionAllowed, granted: true,
            paired: false, integration: .canopyUsesPlanner)
        #expect(admitted)
        let retry = negotiation.retryLimited(requested: requested, admitted: admitted)
        #expect(!retry)
        #expect(!negotiation.limited)
        // Without a turn, reuse stays idle (no execution authority).
        #expect(access.reuse(general: admitted) == .idle)
        // Once a turn begins with grant, reuse becomes ready.
        access.localTurn = true
        #expect(access.reuse(general: admitted) == .ready)
        // Withdrawing consent revokes both session admission and active reuse.
        access.consent = false
        #expect(!access.sessionAllowed)
        #expect(access.reuse(general: admitted) == .stop)
    }

    @Test func partialEchoOrNativeVetoRequiresOneLimitedHandshake() {
        let echo = ["act.general.v1", "task.progress", "task.started", "permits.hmac", "action.execute"]
        for native in [true, false] {
            var negotiation = GeneralActionNegotiation()
            let capabilities = native ? echo : echo + ["act.repeat.v1"]
            let granted = BrainConnection.negotiatedGeneralActions(requested: true,
                capabilities: capabilities, synchronized: true)
            let retry = negotiation.retryLimited(requested: true, admitted: native && granted)
            #expect(retry && negotiation.limited)
            let again = negotiation.retryLimited(requested: false, admitted: false)
            #expect(!again && negotiation.limited)
        }
        var negotiation = GeneralActionNegotiation()
        let success = negotiation.retryLimited(requested: true, admitted: true)
        #expect(!success && !negotiation.limited)
    }

    @Test func bothEndsMustAgreeAndPairingAlwaysVetoes() {
        for requested in [true, false] {
            for granted in [true, false] {
                for paired in [true, false] {
                    for integration in BrainIntegrationMode.allCases {
                        let allowed = DesktopActionExecutor.allowsGeneralActions(
                            requested: requested, granted: granted, paired: paired, integration: integration)
                        #expect(allowed == (requested && granted && !paired && integration == .canopyUsesPlanner))
                    }
                }
            }
        }
    }

    @Test func changedMailCardOnlyAcknowledgesTheUpdatedPlan() throws {
        let plan = "Account “Work” · Mailbox “Inbox”\nKeep the newest 5 of 9. Archive 4 messages."
        let request = ActionConfirmation(app: "Mail", title: "Mail changed", detail: plan, reason: "", mailUpdate: true)
        let card = try #require(ApprovalCard.native(request))
        #expect(card.title == "Mail changed. Previous approval canceled.")
        #expect(card.details.contains(.text(ApprovalText.exact(plan), title: "Updated scope and plan")))
        #expect(card.warnings.contains { $0.contains("Start a new request") })
        #expect(card.yes == "Got it" && card.no == "Cancel" && card.yesAnswer == .checked)
        let now = ContinuousClock.now
        let wait = Wait()
        var allowed: Bool?
        EditReviewPanel.resolve(card.yesAnswer, pointer: wait, requiresRest: true,
                                deadline: now + .seconds(1)) { allowed = $0 }
        #expect(allowed == false && !wait.waiting)
        var time = now
        var answer: ApprovalAnswer?
        let session = ApprovalSession(card, deadline: now + .seconds(1), now: { time }) { answer = $0 }
        session.read(length: 10, seenTo: 10, visible: 10)
        time = now + .seconds(1)
        session.sayYes(.realClick)
        #expect(answer == .expired)
    }

    @Test func mailPlanIsShownInFullForOneApproval() throws {
        let plan = "Account “Work” · Mailbox “Inbox”\nKeep newest 5 of 8. Archive rows 2, 5, 7."
        let request = ActionConfirmation(app: "Mail", title: "Archive 3 selected messages?",
                                         detail: plan, reason: "Review the scope.", mailPlan: true)
        let card = try #require(ApprovalCard.native(request))
        #expect(card.title == "Allow this Mail step?")
        #expect(card.details.contains(.text(ApprovalText.exact(plan), title: "Scope and plan")))
        #expect(card.yes == "Allow once")
    }
}
