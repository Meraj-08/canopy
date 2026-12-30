import CoreGraphics
import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct MotionIntentTests {
    private func key(_ detector: HumanTakeoverDetector, code: UInt16, pid: pid_t, flags: CGEventFlags = []) throws {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        event.flags = flags
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(pid))
        detector.receive(.keyDown, event)
    }

    private func receipt() throws -> BrainServerEvent {
        let raw = #"{"type":"task.updated","session":"ss","data":{"route":"planner","provider":"local:fixture","task":{"task_id":"task_12345678","mode":"drive","commands_dispatched":1,"commands_verified":0,"status":"failed","summary":"Stopped"},"results":[{"cmd_id":"move-task_12345678-c","status":"failed","ok":false,"dispatch_certainty":"not_sent","dispatched":true,"retryable":false,"reason":"Stopped"}]}}"#
        return try #require(BrainServerEvent.parse(jsonString: raw, expectedSession: "ss"))
    }

    enum Input: CaseIterable {
        case letter, paste, escape, target, unknown, shortcut, noFocus, lostFocus, stop, duplicate, replacement, beforeReceipt
    }

    @Test(arguments: Input.allCases)
    func editorKeyAfterSettlement(_ input: Input) async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let broker = try ExecutionBroker(directory: home)
        let session = LiveSessionController(foreground: { nil }, conversations: ConversationStore(inMemory: true),
                                            isolatedWriter: broker)
        try #require(session.preferences.update { $0.driveConsent = true; $0.confirmations = true })
        session.activeMode = .drive
        let gate = LiveExecutionAuthority(mode: .drive)
        let admitted = gate.admit(startMonitor: { { true } })
        try #require(admitted)
        let detector = HumanTakeoverDetector(revoking: gate, probe: .init(frontmostPID: { 501 }, windows: { [] }))
        detector.arm()
        session.authority = gate
        session.takeoverDetector = detector
        let grant = try broker.local("Move the pointer")
        session.grant = grant
        try #require(session.beginTurn(goal: "Move the pointer", target: nil, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        let command = "move-task_12345678-c"
        session.currentTurn?.record(id: command, kind: "visual_act", verified: false, certainty: .notSent)
        let refusal = MotionRefusal(target: .init(element: 1, role: "AXButton", frame: .zero), goal: .zero,
                                    session: "ss", command: command, expiry: Date.distantFuture.timeIntervalSince1970,
                                    frameDeadline: .now + .seconds(1.5)) { true }
        session.pendingMotion = .init(refusal: refusal, grantID: grant.id) { gate.isActive }
        if input != .noFocus, input != .paste { session.motionComposerFocusChanged(true) }
        if input == .beforeReceipt {
            try key(detector, code: 46, pid: getpid())
            #expect(!gate.isActive && !detector.isArmed)
            return
        }
        await session.handleServerEvent(try receipt())
        try #require(session.pendingMotion != nil && session.grant == nil && !session.isRunning)
        if input == .paste { session.motionComposerFocusChanged(true) }
        switch input {
        case .stop:
            session.stopTask()
            #expect(session.pendingMotion == nil && !gate.isActive)
            return
        case .duplicate:
            await session.handleServerEvent(try receipt())
            #expect(session.pendingMotion == nil)
        case .replacement:
            session.grant = try broker.local("Another request")
            #expect(session.pendingMotion == nil)
            session.release(stopped: true)
        case .lostFocus:
            session.motionComposerFocusChanged(false)
            session.motionComposerFocusChanged(true)
            #expect(session.pendingMotion == nil)
        default: break
        }
        let pid: pid_t = input == .target ? 501 : input == .unknown ? 0 : getpid()
        let code: UInt16 = input == .escape ? 53 : input == .paste ? 9 : 46
        try key(detector, code: code, pid: pid, flags: input == .paste || input == .shortcut ? .maskCommand : [])
        guard input == .letter || input == .paste else {
            #expect(!gate.isActive && !detector.isArmed)
            session.draft.editorText.wrappedValue = "Move the pointer to that same target"
            #expect(!session.sendCommand(session.draft.text, mode: .drive))
            #expect(session.draft.notice.contains("No current target"))
            return
        }
        #expect(gate.isActive && detector.isArmed)
        session.draft.editorText.wrappedValue = "Move the pointer to that same target"
        try key(detector, code: 36, pid: getpid())
        #expect(!session.submitDraft())
        #expect(session.draft.notice.contains("New move requested"))
        #expect(session.pendingMotion == nil && session.grant == nil && session.currentTurn == nil)
        #expect(!session.sendCommand(session.draft.text, mode: .drive))
        #expect(session.draft.notice.contains("No current target"))
        try key(detector, code: 46, pid: getpid())
        #expect(!gate.isActive && !detector.isArmed)
    }

    @Test func expiredComposerDoesNotSpareInput() throws {
        let detector = HumanTakeoverDetector { _ in }
        detector.arm()
        detector.beginMotionComposer(until: .now - .seconds(1))
        try key(detector, code: 46, pid: getpid())
        #expect(!detector.isArmed && !detector.endMotionComposer())
    }

    @Test func terminalWithoutLocalPinCannotMoveOrFinishAnotherTurn() async throws {
        let session = LiveSessionController(foreground: { nil }, conversations: ConversationStore(inMemory: true))
        session.activeMode = .drive
        let event = try receipt()
        try #require(session.beginTurn(goal: "Move the pointer", target: nil, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        session.currentTurn?.record(id: "move-task_12345678-c", kind: "visual_act", verified: false, certainty: .notSent)
        await session.handleServerEvent(event)
        #expect(session.currentTurn == nil && !session.isRunning && session.pendingMotion == nil)
        #expect(session.conversations.selectedConversation?.entries.last?.status == .failed)
        session.draft.editorText.wrappedValue = "Move the pointer to that same target"
        #expect(!session.sendCommand(session.draft.text, mode: .drive))
        #expect(session.draft.notice.contains("Nothing moved"))
        #expect(session.grant == nil && session.connection == nil && session.currentTurn == nil)

        try #require(session.beginTurn(goal: "Another task", target: nil, mode: .drive))
        let replacement = try #require(session.currentTurn)
        session.taskStarted = true
        session.isRunning = true
        await session.handleServerEvent(event)
        #expect(session.currentTurn === replacement && session.isRunning && session.taskStarted)
        #expect(session.pendingMotion == nil && session.grant == nil)
    }
}
