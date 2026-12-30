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

    @Test func exactLiteralAndOneUse() throws {
        try fixture { session in
            let literal = "  Blue, e\u{301} 👋  \n"
            let request = "Correct declined draft to " + literal
            let parsed = try #require(LiveSessionController.draftReplacement(request))
            #expect(parsed.utf8.elementsEqual(literal.utf8))
            var reads = 0
            try stage(session) { reads += 1; return true }
            session.draft.editorText.wrappedValue = request
            #expect(!session.submitDraft())
            #expect(session.statusLine.contains("still blank"))
            #expect(!session.submitDraft())
            #expect(session.statusLine == "Draft correction unavailable. Nothing was sent.")
            #expect(reads == 1)
            #expect(!session.isRunning && session.grant == nil && session.pendingApproval == nil)
            #expect(session.draft.text.utf8.elementsEqual(request.utf8))
        }
    }

    private func stage(_ session: LiveSessionController, compare: @escaping @MainActor () -> Bool) throws {
        let turn = try #require(ConversationTurn(store: session.conversations, requestID: UUID(), goal: "Create a draft",
                                                  target: "com.apple.TextEdit", mode: .drive, typed: true))
        session.currentTurn = turn
        session.activeEntryID = turn.entryID
        turn.confirmDraftDecline()
        turn.draftComparison = .init(entry: turn.entryID, revision: session.draft.revision, compare: compare)
        session.finishTurn(.refused, summary: "Declined")
        try #require(session.pendingDraftCorrection != nil)
    }

    @Test(arguments: ["mic", "generated", "changed", "resume", "blank", "colon", "other", "disconnect", "stale", "conflict", "stop"])
    func invalidation(_ scenario: String) throws {
        try fixture { session in
            var reads = 0
            try stage(session) { reads += 1; return false }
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
        let motion = MotionRefusal(target: .init(element: 1, role: "AXButton", frame: .zero), goal: .zero,
                                   session: "ss", command: "move-task_12345678-c",
                                   expiry: Date.distantFuture.timeIntervalSince1970,
                                   frameDeadline: .now + .seconds(1)) { true }
        session.pendingMotion = .init(refusal: motion, grantID: UUID()) { true }
    }

    @Test(arguments: ["workspace", "draft", "command"], [false, true])
    func rejectedCorrectionRetiresPendingState(_ route: String, motion: Bool) throws {
        try fixture { session in
            var reads = 0
            let detector = HumanTakeoverDetector(probe: .init(frontmostPID: { getpid() }, windows: { [] })) { _ in }
            if motion {
                detector.arm()
                session.takeoverDetector = detector
                stageMotion(session)
                detector.beginMotionComposer(until: .now + .seconds(10))
            } else {
                try stage(session) { reads += 1; return true }
            }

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
            if motion {
                let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
                event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(getpid()))
                detector.receive(.keyDown, event)
                #expect(!detector.isArmed)
            }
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

    @Test func duplicateTerminalInvalidatesComparison() async throws {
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
        turn.confirmDraftDecline()
        turn.draftComparison = .init(entry: turn.entryID, revision: session.draft.revision) {
            Issue.record("Replayed terminal")
            return false
        }
        let terminal = BrainServerEvent.taskUpdated(status: "declined", summary: "Declined")
        await session.handleServerEvent(terminal)
        try #require(session.pendingDraftCorrection != nil && session.currentTurn == nil && !session.isRunning)
        await session.handleServerEvent(terminal)
        #expect(session.pendingDraftCorrection == nil)
    }
}
