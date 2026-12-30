import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct DeclinedDraftCorrectionTests {
    private func fixture(_ run: (LiveSessionController) throws -> Void) throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let file = URL.temporaryDirectory.appending(path: domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: file)
        }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(fileURL: file))
        session.activeMode = .drive
        session.setHUDVisible(true)
        session.accessibilityAllowed = { false }
        try run(session)
    }

    @Test(arguments: ["Correct declined draft: Blue", "Correct declined draft:", " correct DECLINED draft: X"])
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
            let literal = "  Blue e\u{301} 👋  \n"
            let request = "Correct declined draft: " + literal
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

    private func stage(_ session: LiveSessionController, compare: @escaping () -> Bool) throws {
        let turn = try #require(ConversationTurn(store: session.conversations, requestID: UUID(), goal: "Create a draft",
                                                  target: "com.apple.TextEdit", mode: .drive, typed: true))
        session.currentTurn = turn
        session.activeEntryID = turn.entryID
        turn.confirmDraftDecline()
        turn.draftComparison = .init(entry: turn.entryID, revision: session.draft.revision, compare: compare)
        session.finishTurn(.refused, summary: "Declined")
        try #require(session.pendingDraftCorrection != nil)
    }

    @Test(arguments: ["mic", "generated", "changed", "resume", "blank", "other", "disconnect", "stale", "conflict", "stop"])
    func invalidation(_ scenario: String) throws {
        try fixture { session in
            var reads = 0
            try stage(session) { reads += 1; return false }
            let request = "Correct declined draft: Blue"
            switch scenario {
            case "mic": session.micEnabled = true; session.micEnabled = false
            case "generated": session.draft.load(request, voiceDerived: true)
            case "resume": _ = session.sendCommand("Resume", mode: .drive)
            case "blank": _ = session.sendCommand("Correct declined draft:   ", mode: .drive)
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
            let event = try #require(detector.observeKeyDown(keyCode: code, flags: code == 9 ? .maskCommand : []))
            #expect(event.kind == .keyPress && gate.isRevoked)
            session.handleTakeover(event, gate: gate)
            session.draft.editorText.wrappedValue = "Correct declined draft: Blue"
            #expect(!session.submitDraft())
            #expect(session.statusLine == "Draft correction unavailable. Nothing was sent.")
            #expect(session.pendingDraftCorrection == nil && gate.lastWriteTimestamp == nil)
        }
    }

    @Test func duplicateTerminalInvalidatesComparison() async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let file = URL.temporaryDirectory.appending(path: domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: file)
        }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(fileURL: file))
        session.activeMode = .drive
        try stage(session) { Issue.record("Replayed terminal"); return false }
        await session.handleServerEvent(.taskUpdated(status: "declined", summary: "Declined"))
        #expect(session.pendingDraftCorrection == nil)
    }
}
