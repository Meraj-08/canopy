import ApplicationServices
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

    #if DEBUG
    @Test(arguments: ["original", "replacement", "revoked", "expired", "superseded", "duringScan",
                      "finalStop", "finalRevoke", "finalRegrant", "finalRevision",
                      "finalOtherWindow", "finalOtherApp", "finalMissingFocus", "finalFocusStop", "finalFocusRevoke", "finalFocusLate"])
    func compareAfterNativeCleanup(_ scenario: String) async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let broker = try ExecutionBroker(directory: home)
        let pid = pid_t.max
        let window = AXUIElementCreateApplication(pid)
        let element = AXUIElementCreateApplication(pid - 1)
        let replacement = AXUIElementCreateApplication(pid - 2)
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.canvas", window: window))
        let otherWindow = try #require(DesktopTarget(pid: pid, bundle: target.bundle, window: replacement))
        let otherApp = try #require(DesktopTarget(pid: pid - 1, bundle: "com.example.other", window: replacement))
        let gate = LiveExecutionAuthority(mode: .drive)
        var finalScans = 0
        var postScanReads = 0
        var late = false
        var consentDeadlines: [ContinuousClock.Instant?] = []
        let session = LiveSessionController(foreground: {
            guard finalScans > 0, let deadline = MotionComparison.deadline else { return target }
            postScanReads += 1
            #expect(consentDeadlines.last == .some(deadline))
            switch scenario {
            case "finalOtherWindow": return otherWindow
            case "finalOtherApp": return otherApp
            case "finalMissingFocus": return nil
            case "finalFocusStop": gate.recordStopRequested()
            case "finalFocusRevoke": gate.revoke()
            case "finalFocusLate": late = true
            default: break
            }
            return target
        }, conversations: ConversationStore(inMemory: true), isolatedWriter: broker)
        session.activeMode = .drive
        try #require(session.preferences.update { $0.driveConsent = true; $0.confirmations = true })
        try #require(gate.admit { { true } })
        let transport = RecordingEventTransport()
        gate.inputDriver = LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false)
        let detector = HumanTakeoverDetector(revoking: gate, probe: .init(frontmostPID: { pid }, windows: { [] }))
        detector.arm()
        session.takeoverDetector = detector
        session.authority = gate
        session.connection = BrainConnection(authority: gate)
        session.connectionState = .connected
        session.boundTarget = target
        let scope = WindowCaptureScope(pid: pid, bundle: target.bundle, windowID: 15,
            bounds: CGRect(x: 0, y: 0, width: 400, height: 300),
            display: DisplayGeometry(id: 3, widthPt: 1440, heightPt: 900, scale: 2))
        var sourceReads = 0
        var finalRead = false
        let stream = session.makeWindowStream(for: target, windows: WindowFacts(
            permitted: { true }, focused: { [weak session] _, _ in
                consentDeadlines.append(MotionComparison.deadline)
                if finalRead {
                    finalScans += 1
                    switch scenario {
                    case "finalStop": gate.recordStopRequested()
                    case "finalRevoke": gate.revoke()
                    case "finalRegrant":
                        gate.revoke()
                        let replacement = LiveExecutionAuthority(mode: .drive)
                        #expect(replacement.admit { { true } })
                        session?.authority = replacement
                    case "finalRevision":
                        gate.received(.taskUpdated(status: "stopped", summary: "Interrupted"))
                        gate.finishInterruption()
                        #expect(gate.isActive)
                    default: break
                    }
                }
                return scope
            },
            listed: { [[kCGWindowIsOnscreen as String: true, kCGWindowOwnerPID as String: pid,
                        kCGWindowNumber as String: $0, kCGWindowName as String: "Canvas"]] },
            find: { _ in Issue.record("Unexpected window lookup"); return nil }))
        session.windowStream = stream
        session.screenCaptureEnabled = true
        let pinned = try #require(stream.pin(scope))
        stream.deliver(from: stream.makeOutput(for: pinned), scope: pinned)
        defer { stream.close() }
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
        session.executor = executor
        executor.generalActions = true
        executor.syntheticWindow = .init(target: target, scope: scope,
            observation: DesktopObservation(bundleID: target.bundle, elements: [], scopeID: UUID()))
        var scans = 0
        executor.syntheticWindow?.motionReader = .init(text: { node, _ in node == window ? "AXWindow" : "AXCanvas" },
            frame: { _ in nil }, parent: { _ in window }, children: { node, _ in
                guard node == window else { return ([], .complete) }
                scans += 1
                #expect(MotionComparison.deadline != nil)
                #expect(consentDeadlines.last == .some(MotionComparison.deadline))
                if scenario == "duringScan" { gate.recordStopRequested() }
                return ([scenario == "replacement" ? replacement : element], .complete)
            }, acceptsText: { _ in false })
        let grant = try broker.local("Move the pointer")
        session.grant = grant
        try #require(session.beginTurn(goal: "Move the pointer", target: target, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(
            #"{"cmd_id":"move-task_12345678-c","kind":"visual_act","args":{"operation":"move"}}"#.utf8))
        gate.received(.execute(action))
        session.currentTurn?.record(id: action.id, kind: action.kind, verified: false, certainty: .notSent)
        session.nativeActionPending = true
        executor.generalConsent = { [weak session] in session?.grant == grant && session?.currentTurn != nil }
        let refusal = MotionRefusal(target: .init(element: AnyHashable(element), role: "AXCanvas", frame: .zero,
                                                   parents: [AnyHashable(window)]),
            session: "ss", command: action.id, expiry: Date.distantFuture.timeIntervalSince1970,
            frameDeadline: scenario == "expired" ? .now : .now + .milliseconds(500),
            comparisonNow: { late ? .now + .seconds(1) : .now },
            sourceCurrent: {
                sourceReads += 1
                finalRead = sourceReads == 2
                defer { finalRead = false }
                return stream.consentIsCurrent
            }) { true }
        try #require(session.stageMotionRefusal(refusal, command: action.id))
        session.finishNativeAction(executor)
        session.motionComposerFocusChanged(true)
        await session.handleServerEvent(try receipt())
        try #require(!session.nativeActionPending && executor.generalConsent == nil && session.currentTurn == nil)
        try #require(session.grant == nil && !session.taskStarted && !session.isRunning)
        if scenario == "original" { try await Task.sleep(until: refusal.frameDeadline + .milliseconds(30)) }
        if scenario != "expired" { try key(detector, code: 46, pid: getpid()) }
        session.draft.editorText.wrappedValue = "Move the pointer to that same target"
        if scenario == "revoked" { _ = executor.revokeCaptureScope() }
        if scenario == "superseded" { session.activeEntryID = UUID() }
        consentDeadlines.removeAll()
        #expect(!session.submitDraft())
        #expect(MotionComparison.deadline == nil)
        if scenario == "original" {
            #expect(consentDeadlines.count >= 2)
            #expect(!consentDeadlines.contains(nil) && Set(consentDeadlines).count == 1)
        }
        #expect(session.draft.notice.contains("same accessible element was found") == (scenario == "original"))
        let finalConsent = scenario.hasPrefix("final") || scenario == "original"
        #expect(finalScans == (finalConsent ? 1 : 0))
        if scenario == "original" || ["finalOtherWindow", "finalOtherApp", "finalMissingFocus",
                                     "finalFocusStop", "finalFocusRevoke", "finalFocusLate"].contains(scenario) {
            #expect(postScanReads == 1)
        }
        let expected = finalConsent || ["replacement", "duringScan"].contains(scenario) ? 1 : 0
        #expect(scans == expected)
        #expect(!session.sendCommand(session.draft.text, mode: .drive))
        #expect(scans == expected && session.pendingMotion == nil && session.pendingApproval == nil)
        #expect(session.grant == nil && gate.lastWriteTimestamp == nil && transport.events.isEmpty)
    }
    #endif

    enum Input: CaseIterable {
        case delayed, delayedFocus, lostScope, lateReceipt, superseded, cleared, drift, revokedDuringScan
        case loadedLetter, loadedReturn, reassignedLetter, reassignedReturn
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
        let refusal = MotionRefusal(target: .init(element: 1, role: "AXButton", frame: .zero, parents: [2]),
                                    session: "ss", command: command, expiry: Date.distantFuture.timeIntervalSince1970,
                                    frameDeadline: input == .lateReceipt ? .now : .now + .seconds(1.5)) { true }
        var inScope = true
        var scans = 0
        let pending = LiveSessionController.PendingMotion(refusal: refusal, grantID: grant.id,
            authorityCurrent: { gate.isActive }, foregroundCurrent: { inScope }, compare: { reference in
            scans += 1
            if input == .revokedDuringScan { inScope = false }
            return reference.matches(window: 2, limit: 2, current: { true },
                readRole: { $0 == 2 ? "AXWindow" : "AXButton" }, parent: { _ in 2 },
                children: { node, _ in (node == 2 ? [input == .drift ? 3 : 1] : [], .complete) })
        }) { gate.isActive && inScope }
        session.retainMotion(pending, until: refusal.frameDeadline)
        if input != .noFocus, input != .paste, input != .delayedFocus { session.motionComposerFocusChanged(true) }
        if input == .beforeReceipt {
            try key(detector, code: 46, pid: getpid())
            #expect(!gate.isActive && !detector.isArmed)
            return
        }
        await session.handleServerEvent(try receipt())
        if input == .lateReceipt {
            #expect(session.pendingMotion == nil && session.pendingApproval == nil && session.grant == nil)
            try key(detector, code: 46, pid: getpid())
            #expect(!gate.isActive && !detector.isArmed)
            return
        }
        try #require(session.pendingMotion != nil && session.grant == nil && !session.isRunning)
        if [.delayed, .delayedFocus, .lostScope, .superseded].contains(input) {
            try await Task.sleep(until: refusal.frameDeadline + .milliseconds(20))
            #expect(session.pendingApproval == nil && session.grant == nil)
        }
        if input == .paste || input == .delayedFocus { session.motionComposerFocusChanged(true) }
        switch input {
        case .stop:
            session.stopTask()
            #expect(session.pendingMotion == nil && !gate.isActive)
            return
        case .duplicate:
            await session.handleServerEvent(try receipt())
            #expect(session.pendingMotion == nil)
        case .superseded:
            // A different submission consumes the local request even if routing refuses it.
            let target = try #require(DesktopTarget(pid: 100001, bundle: "test.editor", window: nil))
            #expect(!session.submitCommand("Another request", mode: .drive, notes: nil, routedTarget: target))
            #expect(session.pendingMotion == nil && session.grant == nil && session.connection == nil)
        case .replacement:
            session.grant = try broker.local("Another request")
            #expect(session.pendingMotion == nil)
            session.release(stopped: true)
        case .loadedLetter, .loadedReturn, .reassignedLetter, .reassignedReturn:
            try key(detector, code: 31, pid: getpid())
            session.draft.editorText.wrappedValue = "open Aperçu"
            try #require(session.pendingMotion != nil && detector.isArmed)
            if input == .loadedLetter || input == .loadedReturn {
                let ready = session.draft.readyToSubmit(isPrivate: false) { _ in "open preview" }
                try #require(!ready)
                await session.draft.openLookup?.value
                try #require(session.draft.text == "open preview")
            } else {
                session.draft.text = "open Aperçu"
            }
            #expect(session.pendingMotion == nil)
            #expect(!session.draft.isTypedSubmission(session.draft.text))
            let next: UInt16 = input == .loadedReturn || input == .reassignedReturn ? 36 : 46
            try key(detector, code: next, pid: getpid())
            #expect(!detector.isArmed && gate.isRevoked)
            #expect(scans == 0 && session.pendingApproval == nil && gate.lastWriteTimestamp == nil)
            return
        case .cleared:
            session.draft.editorText.wrappedValue = "Another request"
            session.draft.editorText.wrappedValue = ""
            #expect(session.pendingMotion == nil)
        case .lostFocus:
            session.motionComposerFocusChanged(false)
            session.motionComposerFocusChanged(true)
            #expect(session.pendingMotion == nil)
        default: break
        }
        let pid: pid_t = input == .target ? 501 : input == .unknown ? 0 : getpid()
        let code: UInt16 = input == .escape ? 53 : input == .paste ? 9 : 46
        try key(detector, code: code, pid: pid, flags: input == .paste || input == .shortcut ? .maskCommand : [])
        guard [.letter, .paste, .delayed, .delayedFocus, .lostScope, .drift, .revokedDuringScan].contains(input) else {
            #expect(!gate.isActive && !detector.isArmed)
            session.draft.editorText.wrappedValue = "Move the pointer to that same target"
            #expect(!session.sendCommand(session.draft.text, mode: .drive))
            #expect(session.draft.notice.contains("No current target"))
            return
        }
        #expect(gate.isActive && detector.isArmed)
        if input == .letter {
            session.draft.editorText.wrappedValue = "M"
            try key(detector, code: 31, pid: getpid())
            #expect(session.pendingMotion != nil && detector.isArmed)
        }
        session.draft.editorText.wrappedValue = "Move the pointer to that same target"
        try key(detector, code: 36, pid: getpid())
        if input == .lostScope { inScope = false }
        #expect(!session.submitDraft())
        if input == .lostScope {
            #expect(session.draft.notice == "No current target for this request. Nothing moved.")
            #expect(scans == 0)
        } else if input == .drift || input == .revokedDuringScan {
            #expect(session.draft.notice.contains("Couldn’t confirm"))
            #expect(scans == 1)
        } else {
            #expect(session.draft.notice.contains("same accessible element was found"))
            #expect(scans == 1)
        }
        #expect(session.pendingApproval == nil && !session.nativeActionPending)
        #expect(session.pendingMotion == nil && session.grant == nil && session.currentTurn == nil)
        #expect(!session.sendCommand(session.draft.text, mode: .drive))
        #expect(session.draft.notice.contains("No current target"))
        try key(detector, code: 46, pid: getpid())
        #expect(!gate.isActive && !detector.isArmed)
    }

    @Test func settlementDropsEvidenceAndFailedComparisonIsSpent() throws {
        final class Evidence {}
        var evidence: Evidence? = Evidence()
        let retained = { [weak evidence] in evidence != nil }
        let refusal = MotionRefusal(target: .init(element: 1, role: "AXCanvas", frame: .zero, parents: [2]),
                                    session: "ss", command: "move-task_12345678-c",
                                    expiry: Date.distantFuture.timeIntervalSince1970,
                                    frameDeadline: .now + .seconds(1.5)) { [evidence] in evidence != nil }
        evidence = nil
        let event = try receipt()
        try #require(retained())
        try #require(refusal.acknowledge(event, draft: UUID()))
        #expect(!retained())
        let text = "Move the pointer to that same target"
        var scans = 0
        let first = refusal.request(text, typed: true, draft: UUID(), authorityCurrent: { true }) { _ in scans += 1; return false }
        let second = refusal.request(text, typed: true, draft: UUID(), authorityCurrent: { true }) { _ in scans += 1; return true }
        #expect(!first && !second && scans == 1)
    }

    @Test func permitExpiresDuringTyping() async throws {
        let expiry = Date().timeIntervalSince1970 + 0.4
        let refusal = MotionRefusal(target: .init(element: 1, role: "AXButton", frame: .zero, parents: [2]),
                                    session: "ss", command: "move-task_12345678-c", expiry: expiry,
                                    frameDeadline: .now + .seconds(1.5)) { true }
        let event = try receipt()
        try #require(refusal.acknowledge(event, draft: UUID()))
        let deadline = try #require(refusal.editorDeadline)
        try await Task.sleep(for: .milliseconds(450))
        #expect(refusal.editorDeadline == deadline)
        #expect(ContinuousClock.now < refusal.frameDeadline)
        let text = "Move the pointer to that same target"
        let matched = refusal.request(text, typed: true, draft: UUID(), authorityCurrent: { true }, compare: { _ in true })
        #expect(matched)
        #expect(refusal.editorDeadline == nil)
        #expect(!refusal.acknowledge(event, draft: UUID()))
    }

    @Test func expiredComposerDoesNotSpareInput() throws {
        let detector = HumanTakeoverDetector { _ in }
        detector.arm()
        let owner = HumanTakeoverDetector.ComposerOwner.motion(UUID())
        detector.beginComposer(owner, until: .now - .seconds(1))
        try key(detector, code: 46, pid: getpid())
        #expect(!detector.isArmed && !detector.endComposer(owner))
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

private extension LiveSessionController {
    func motionComposerFocusChanged(_ focused: Bool) {
        if focused { composerFocusChanged { true } }
        else { composerFocusChanged(nil) }
    }
}
