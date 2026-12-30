import CoreGraphics
import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct DeclinedDraftCorrectionTests {
    private func fixture(_ run: (LiveSessionController) throws -> Void) throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(inMemory: true))
        session.activeMode = .drive
        session.setHUDVisible(true)
        session.accessibilityAllowed = { false }
        try run(session)
    }

    @Test(arguments: ["Correct declined draft to Blue", "Correct declined draft: Blue", "Correct declined draft to", " correct DECLINED draft: X"])
    func missingReceiptNeverStartsAnOrdinaryRequest(_ text: String) throws {
        try fixture { session in
            session.draft.editorText.wrappedValue = text
            let sent = session.submitDraft()
            #expect(!sent && !session.isRunning && session.currentTurn == nil)
            #expect(session.statusLine == "Draft correction unavailable. Nothing was sent.")
            #expect(session.draft.text == text)
        }
    }

    @Test func byteDifferentSubmissionCannotBorrowTypedRevision() throws {
        let draft = GoalDraft()
        let original = "Correct declined draft to e\u{301}"
        draft.editorText.wrappedValue = original
        let replacement = original.precomposedStringWithCanonicalMapping
        let revision = draft.revision
        draft.editorText.wrappedValue = original
        let unchanged = PanelDraftGate.submit(original, draft: draft, isPrivate: false) {
            draft.isTypedSubmission(original)
        }
        #expect(unchanged && draft.revision == revision)
        let sent = PanelDraftGate.submit(replacement, draft: draft, isPrivate: false) {
            draft.isTypedSubmission(replacement)
        }
        #expect(!sent && draft.revision != revision)
        #expect(draft.text.utf8.elementsEqual(replacement.utf8))
    }

    @Test func exactLiteralAndOneUse() throws {
        try fixture { session in
            let literal = "  Blue, e\u{301} 👋  \n"
            let request = "Correct declined draft to " + literal
            let parsed = try #require(LiveSessionController.draftReplacement(request))
            #expect(parsed.utf8.elementsEqual(literal.utf8))
            var reads = 0
            let detector = try arm(session)
            try stage(session) { reads += 1; return true }
            session.composerFocusChanged { true }
            try key(detector, 9, flags: .maskCommand)
            session.draft.editorText.wrappedValue = request
            #expect(!session.submitDraft())
            #expect(session.statusLine == "Draft correction unavailable. Nothing was sent.")
            #expect(!session.submitDraft())
            #expect(session.statusLine == "Draft correction unavailable. Nothing was sent.")
            #expect(reads == 1)
            #expect(!session.isRunning && session.grant == nil && session.pendingApproval == nil)
            #expect(session.draft.text.utf8.elementsEqual(request.utf8))
        }
    }

    private func stage(_ session: LiveSessionController, deadline: ContinuousClock.Instant = .now + .seconds(10),
                       current: @escaping @MainActor () -> Bool = { true },
                       compare: @escaping @MainActor () -> Bool) throws {
        let turn = try #require(ConversationTurn(store: session.conversations, requestID: UUID(), goal: "Create a draft",
                                                  target: "com.apple.TextEdit", mode: .drive, typed: true))
        session.currentTurn = turn
        session.activeEntryID = turn.entryID
        turn.confirmDraftDecline()
        turn.draftComparison = .init(entry: turn.entryID, revision: session.draft.revision,
                                     deadline: deadline, current: current, compare: { _ in compare() })
        session.finishTurn(.refused, summary: "Declined")
        try #require(session.pendingDraftCorrection != nil)
    }

    @Test(arguments: ["mic", "generated", "changed", "resume", "blank", "colon", "other", "disconnect", "stale", "conflict", "stop"])
    func invalidation(_ scenario: String) throws {
        try fixture { session in
            var reads = 0
            let detector = try arm(session)
            try stage(session) { reads += 1; return false }
            session.composerFocusChanged { true }
            try key(detector, 8)
            let request = "Correct declined draft to Blue"
            switch scenario {
            case "mic": session.micEnabled = true; session.micEnabled = false
            case "generated": session.draft.load(request, voiceDerived: true)
            case "resume": _ = session.sendCommand("Resume", mode: .drive)
            case "blank": _ = session.sendCommand("Correct declined draft to   ", mode: .drive)
            case "colon":
                session.draft.editorText.wrappedValue = "Correct declined draft: Blue"
                #expect(!session.submitDraft())
            case "other":
                session.draft.editorText.wrappedValue = "Open TextEdit"
                #expect(!session.submitDraft())
                #expect(!session.statusLine.contains("Draft correction"))
            case "stop": session.stopTask()
            case "disconnect": session.generation += 1
            case "stale": session.activeEntryID = UUID()
            case "conflict": session.isRunning = true; session.isRunning = false
            default: break
            }
            if scenario != "generated" { session.draft.editorText.wrappedValue = request }
            #expect(!session.submitDraft())
            #expect(session.statusLine == "Draft correction unavailable. Nothing was sent.")
            #expect(session.pendingDraftCorrection == nil)
            #expect(reads == (scenario == "changed" ? 1 : 0))
        }
    }

    private func key(_ detector: HumanTakeoverDetector, _ code: UInt16, pid: pid_t = getpid(),
                     flags: CGEventFlags = []) throws {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        event.flags = flags
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        detector.receive(.keyDown, event)
    }

    private func arm(_ session: LiveSessionController) throws -> HumanTakeoverDetector {
        let gate = LiveExecutionAuthority(mode: .drive)
        let detector = HumanTakeoverDetector(revoking: gate, probe: .init(frontmostPID: { 501 }, windows: { [] }))
        detector.arm(initialCursor: .zero)
        let admitted = gate.admit(startMonitor: { { detector.isArmed } })
        try #require(admitted)
        session.authority = gate
        session.takeoverDetector = detector
        return detector
    }

    @Test(arguments: [false, true])
    func focusedCorrection(_ paste: Bool) throws {
        try fixture { session in
            let detector = try arm(session)
            let gate = try #require(session.authority)
            var reads = 0
            try stage(session) { reads += 1; return gate.isActive }
            session.composerFocusChanged { true }
            let request = "Correct declined draft to Blue"
            if paste {
                try key(detector, 9, flags: .maskCommand)
                session.draft.editorText.wrappedValue = request
            } else {
                let codes: [UInt16] = [8,31,15,15,14,8,17,49,2,14,8,37,34,45,14,2,49,2,15,0,3,17,49,17,31,49,11,37,32,14]
                for (letter, code) in zip(request, codes) {
                    try key(detector, code, flags: letter.isUppercase ? .maskShift : [])
                    session.draft.editorText.wrappedValue.append(letter)
                }
            }
            try #require(detector.isArmed && gate.isActive && session.draft.text == request)
            try key(detector, 36)
            let sent = paste ? session.sendCommand(request, mode: .drive) : session.submitDraft()
            #expect(!sent && session.statusLine == "Draft correction unavailable. Nothing was sent.")
            #expect(!session.submitDraft())
            #expect(reads == 1 && gate.lastWriteTimestamp == nil)
            #expect(session.currentTurn == nil && session.grant == nil && session.pendingApproval == nil)
            try key(detector, 8)
            #expect(!detector.isArmed && gate.isRevoked)
        }
    }

    @Test(arguments: [false, true], [UInt16(8), 36])
    func programmaticReplacementRetiresComposer(_ sameText: Bool, nextKey: UInt16) throws {
        try fixture { session in
            let detector = try arm(session)
            try stage(session) { Issue.record("Unexpected comparison"); return false }
            session.composerFocusChanged { true }
            try key(detector, 8, flags: .maskShift)
            session.draft.editorText.wrappedValue = "C"
            try #require(detector.isArmed && session.pendingDraftCorrection != nil)

            if sameText { session.draft.text = "C" }
            else { session.draft.load("Replacement") }
            #expect(session.pendingDraftCorrection == nil)
            try key(detector, nextKey)
            #expect(!detector.isArmed && session.authority?.isRevoked == true)
        }
    }

    enum Interruption: CaseIterable {
        case blur, staleFocus, staleKey, unknown, otherApp, escape, pointer, shortcut, digit, returnOnly
        case noEvent, scope, disconnect, mic, stop, expired, replacement, cleared, motion
    }

    @Test(arguments: Interruption.allCases)
    func physicalEditRequiresCurrentOwner(_ interruption: Interruption) throws {
        try fixture { session in
            let detector = try arm(session)
            var reads = 0
            var focused = true
            var current = true
            let deadline = ContinuousClock.now + .seconds(interruption == .expired ? -1 : 10)
            try stage(session, deadline: deadline, current: { current }) { reads += 1; return true }
            session.composerFocusChanged { focused }
            let request = "Correct declined draft to Blue"
            if ![.noEvent, .returnOnly, .expired].contains(interruption) {
                try key(detector, 8)
                try #require(detector.isArmed)
                session.draft.editorText.wrappedValue = "C"
            }
            switch interruption {
            case .blur:
                session.composerFocusChanged(nil)
                session.composerFocusChanged { true }
                try key(detector, 8)
            case .staleFocus: focused = false
            case .staleKey:
                let delayed = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: true))
                delayed.timestamp = 1_000_000
                delayed.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
                detector.receive(.keyDown, delayed)
            case .unknown: try key(detector, 9, pid: 0, flags: .maskCommand)
            case .otherApp: try key(detector, 8, pid: 501)
            case .escape: try key(detector, 53)
            case .pointer: detector.observeMouseClick(at: .zero)
            case .shortcut: try key(detector, 8, flags: .maskCommand)
            case .digit: try key(detector, 18)
            case .returnOnly: try key(detector, 36)
            case .noEvent: break
            case .scope: current = false
            case .disconnect: session.generation += 1
            case .mic: session.micEnabled = true; session.micEnabled = false
            case .stop: session.stopTask()
            case .expired: try key(detector, 8)
            case .replacement: session.activeEntryID = UUID()
            case .cleared: session.draft.editorText.wrappedValue = ""
            case .motion: stageMotion(session)
            }
            if [.blur, .staleKey, .unknown, .otherApp, .escape, .pointer, .shortcut, .digit, .returnOnly, .expired].contains(interruption) {
                #expect(!detector.isArmed && session.authority?.isRevoked == true)
            }
            session.draft.editorText.wrappedValue = request
            #expect(!session.submitDraft())
            #expect(session.statusLine == "Draft correction unavailable. Nothing was sent.")
            #expect(reads == 0 && session.pendingDraftCorrection == nil && session.pendingMotion == nil)
            #expect(session.currentTurn == nil && session.grant == nil && session.pendingApproval == nil)
        }
    }

    @Test func staleOwnerCannotConsumeOrSupplyAnEdit() throws {
        try fixture { session in
            let detector = try arm(session)
            let motion = HumanTakeoverDetector.ComposerOwner.motion(UUID())
            let draft = HumanTakeoverDetector.ComposerOwner.draft(UUID())
            detector.beginComposer(motion, until: .now + .seconds(1))
            try key(detector, 9, flags: .maskCommand)
            #expect(!detector.endComposer(draft))
            #expect(detector.endComposer(motion))
            detector.beginComposer(draft, until: .now + .seconds(1))
            #expect(!detector.endComposer(motion))
            #expect(!detector.endComposer(draft))
        }
    }

    @Test(arguments: [UInt16(0), 9])
    func physicalEditorInputStillRevokes(_ code: UInt16) throws {
        try fixture { session in
            let gate = LiveExecutionAuthority(mode: .drive)
            let probe = TouchProbe(frontmostPID: { getpid() }, windows: { [] })
            let detector = HumanTakeoverDetector(revoking: gate, probe: probe)
            detector.arm(initialCursor: .zero)
            let admitted = gate.admit(startMonitor: { { detector.isArmed } })
            try #require(admitted)
            session.authority = gate
            session.takeoverDetector = detector
            try stage(session) { gate.isActive }
            let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
            event.flags = code == 9 ? .maskCommand : []
            event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
            detector.receive(.keyDown, event)
            #expect(!detector.isArmed && gate.isRevoked)
            session.handleTakeover(try #require(detector.recentTakeoverEvents.last), gate: gate)
            session.draft.editorText.wrappedValue = "Correct declined draft to Blue"
            #expect(!session.submitDraft())
            #expect(session.statusLine == "Draft correction unavailable. Nothing was sent.")
            #expect(session.pendingDraftCorrection == nil && gate.lastWriteTimestamp == nil)
        }
    }

    private func stageMotion(_ session: LiveSessionController) {
        let motion = MotionRefusal(target: .init(element: 1, role: "AXButton", frame: .zero, parents: [2]),
                                   session: "ss", command: "move-task_12345678-c",
                                   expiry: Date.distantFuture.timeIntervalSince1970,
                                   frameDeadline: .now + .seconds(1)) { true }
        session.pendingMotion = .init(refusal: motion, grantID: UUID(), validate: { false }, authorityCurrent: { false },
                                      foregroundCurrent: { false }, compare: { _ in false }) { true }
    }

    @Test(arguments: ["workspace", "draft", "command"], [false, true])
    func rejectedCorrectionRetiresPendingState(_ route: String, motion: Bool) throws {
        try fixture { session in
            var reads = 0
            let detector = HumanTakeoverDetector(probe: .init(frontmostPID: { getpid() }, windows: { [] })) { _ in }
            detector.arm()
            session.takeoverDetector = detector
            if motion {
                stageMotion(session)
                detector.beginComposer(.motion(try #require(session.pendingMotion).grantID), until: .now + .seconds(10))
            } else {
                try stage(session) { reads += 1; return true }
                session.composerFocusChanged { true }
            }
            try key(detector, 9, flags: .maskCommand)
            try #require(detector.isArmed)

            let blocked = "Correct declined draft to OTP 123456"
            session.draft.editorText.wrappedValue = blocked
            let sent = switch route {
            case "workspace": WorkspaceDraftGate.submit(session, destination: nil, openAssistant: nil)
            case "draft": session.submitDraft()
            default: session.submitCommand(blocked, mode: .drive, notes: nil, typed: true)
            }
            #expect(!sent)
            let refusal = route == "workspace" ? session.draft.notice : session.statusLine
            #expect(refusal == RequestGuard.refusal)
            #expect(session.pendingDraftCorrection == nil && session.pendingMotion == nil)
            #expect(reads == 0 && session.draft.text == blocked)
            try key(detector, 0)
            #expect(!detector.isArmed)
            session.draft.editorText.wrappedValue = "Correct declined draft to Blue"
            #expect(!session.submitDraft())
            #expect(session.statusLine == "Draft correction unavailable. Nothing was sent.")
            #expect(reads == 0 && session.currentTurn == nil && session.grant == nil)
            #expect(!session.isRunning && session.pendingApproval == nil && session.connection == nil)
        }
    }

    @Test func unrelatedRequestKeepsOrdinaryAdmission() throws {
        try fixture { session in
            try stage(session) { Issue.record("Unexpected comparison"); return false }
            session.draft.editorText.wrappedValue = "Describe this window"
            #expect(!WorkspaceDraftGate.submit(session, destination: nil, openAssistant: nil))
            #expect(session.taskView.blocker == .noAccessibility)
            #expect(session.pendingDraftCorrection == nil && !session.isRunning)
        }
    }

    @Test func reservedRequestsRetireEachOther() throws {
        try fixture { session in
            try stage(session) { Issue.record("Unexpected draft read"); return true }
            session.draft.editorText.wrappedValue = "Move the pointer to that same target"
            #expect(!session.sendCommand(session.draft.text, mode: .drive))
            #expect(session.pendingDraftCorrection == nil)
            stageMotion(session)
            session.draft.editorText.wrappedValue = "Correct declined draft to Blue"
            #expect(!session.submitDraft())
            #expect(session.pendingMotion == nil && !session.isRunning)
        }
    }

    @Test(arguments: ["same", "different", "duplicate", "expiredPermit"])
    func terminalSettlementAndPanelSubmission(_ scenario: String) async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(inMemory: true))
        session.activeMode = .drive
        let turn = try #require(ConversationTurn(store: session.conversations, requestID: UUID(), goal: "Create a draft",
                                                target: "com.apple.TextEdit", mode: .drive, typed: true))
        session.currentTurn = turn
        session.activeEntryID = turn.entryID
        session.isRunning = true
        session.taskStarted = true
        let detector = try arm(session)
        session.composerFocusChanged { true }
        turn.confirmDraftDecline()
        let origin = DocumentBlankness.Origin(sessionID: "session", localTaskID: UUID(), revision: 4,
                                              creationID: "create", scopeID: UUID(), windowID: 33)
        let review = DraftReview(id: UUID(), turn: turn.entryID, task: "task", command: "declined", declinedHash: "amber".hashValue,
                                 fresh: .init(origin: origin, binding: UUID(), generation: 5, fieldRef: 7),
                                 display: 1, expires: .now + .seconds(10),
                                 permitExpiry: Date().timeIntervalSince1970 + (scenario == "expiredPermit" ? -1 : 20))
        var reads = 0
        let comparison = DraftComparison(review: review, window: 33, field: 7) {
            reads += 1
            return (scenario == "different" ? 34 : 33, [7])
        }
        turn.draftComparison = .init(entry: turn.entryID, revision: session.draft.revision,
                                     deadline: comparison.expires, current: { true }, compare: comparison.consume)
        let terminal = BrainServerEvent.taskUpdated(status: "declined", summary: "Declined")
        await session.handleServerEvent(terminal)
        try #require(session.pendingDraftCorrection != nil && session.currentTurn == nil && !session.isRunning)
        if scenario == "duplicate" {
            await session.handleServerEvent(terminal)
            #expect(session.pendingDraftCorrection == nil)
        }
        try key(detector, 9, flags: .maskCommand)
        let valid = scenario == "same" || scenario == "different"
        #expect(detector.isArmed == valid)
        let text = "Correct declined draft to Blue"
        session.draft.editorText.wrappedValue = text
        let sent = PanelDraftGate.submit(text, draft: session.draft, isPrivate: false) { session.submitDraft() }
        #expect(!sent && session.statusLine == "Draft correction unavailable. Nothing was sent.")
        #expect(!session.submitDraft() && session.draft.text == text)
        #expect(reads == (valid ? 1 : 0))
        #expect(session.grant == nil && session.currentTurn == nil && !session.nativeActionPending)
    }
}
