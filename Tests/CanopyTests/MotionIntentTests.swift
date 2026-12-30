import AppKit
import ApplicationServices
import SwiftUI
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

    private func receipt(includeID: Bool = true) throws -> BrainServerEvent {
        let raw = #"{"type":"task.updated","session":"ss","data":{"route":"planner","provider":"local:fixture","task":{"task_id":"task_12345678","mode":"drive","commands_dispatched":1,"commands_verified":0,"status":"failed","summary":"Stopped"},"results":[{"cmd_id":"move-task_12345678-c","status":"failed","ok":false,"dispatch_certainty":"not_sent","dispatched":true,"retryable":false,"reason":"Stopped"}]}}"#
        let row = includeID ? raw : raw.replacingOccurrences(of: #""cmd_id":"move-task_12345678-c","#, with: "")
        return try #require(BrainServerEvent.parse(jsonString: row, expectedSession: "ss"))
    }

    #if DEBUG
    @Test(.serialized, arguments: ["idless", "original", "replacement", "revoked", "expired", "superseded", "duringScan",
                      "checkDenied", "checkWriter", "checkScope", "checkStop", "checkConnection",
                      "finalStop", "finalRevoke", "finalRegrant", "finalRevision",
                      "finalOtherWindow", "finalOtherApp", "finalMissingFocus", "finalFocusStop", "finalFocusRevoke", "finalFocusLate",
                      "approvedFocusDrift", "approvedFocusStatic", "approvedOtherWindow", "approve", "settlingExpiry", "decline", "missing", "changed", "outside", "stop", "newDraft",
                      "lostFocus", "wrongSize", "offWindow", "revokedAfter", "duplicate",
                      "late", "disconnected", "reparented", "ambiguous", "newTask", "slowApproval", "grew", "timeout",
                      "writerDuringReview", "writerDuringCapture", "uncertainWriter", "duplicateReturn",
                      "overlayDuringReview", "overlayDuringCapture", "menuReadError", "otherWindowFocus",
                      "incompleteContainer", "initialPrivacyStop", "approvedPrivacyStop",
                      "correctionDuringReview", "motionDuringCorrection"])
    func compareAfterNativeCleanup(_ scenario: String) async throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let broker = try ExecutionBroker(directory: home)
        let pid = pid_t.max
        let window = AXUIElementCreateApplication(pid - 5)
        let element = AXUIElementCreateApplication(pid - 1)
        let replacement = AXUIElementCreateApplication(pid - 2)
        let target = try #require(DesktopTarget(pid: pid, bundle: "com.example.canvas", window: window))
        let otherWindow = try #require(DesktopTarget(pid: pid, bundle: target.bundle, window: replacement))
        let otherApp = try #require(DesktopTarget(pid: pid - 1, bundle: "com.example.other", window: replacement))
        let gate = LiveExecutionAuthority(mode: .drive)
        var finalScans = 0
        var postScanReads = 0
        var sampleOnFocus: (@MainActor () -> Void)?
        var switchedAt: ContinuousClock.Instant?
        var switchObserved = false
        var approvedRead = false
        var late = false
        var consentDeadlines: [ContinuousClock.Instant?] = []
        let session = LiveSessionController(foreground: {
            if let sample = sampleOnFocus {
                sampleOnFocus = nil
                sample()
            }
            if let switchedAt {
                #expect(MotionComparison.deadline == switchedAt)
                switchObserved = true
                return otherWindow
            }
            guard finalScans > 0, let deadline = MotionComparison.deadline else { return target }
            postScanReads += 1
            if postScanReads == 1 { #expect(consentDeadlines.last == .some(deadline)) }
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
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false)
        gate.inputDriver = driver
        defer { withExtendedLifetime(driver) {} }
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
                if approvedRead && scenario == "approvedOtherWindow" {
                    // The shared window stays visible and consent still succeeds.
                    switchedAt = MotionComparison.deadline
                }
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
        let cache = try #require(stream.activeMotionCache)
        let sampleDuringFocus = scenario == "approvedFocusDrift" || scenario == "approvedFocusStatic"
        var sampled = false
        if scenario == "missing" || sampleDuringFocus {
            let old = CapturedObservationFrame(seq: 5, jpeg: Data([1]), captureGeneration: stream.currentGeneration,
                scope: pinned, sample: Array(repeating: 40, count: 256), timestamp: Date().timeIntervalSince1970,
                imageSizePx: CGSize(width: 800, height: 600))
            try #require(cache.publishStill(old))
        }
        let revision = try #require(cache.comparisonRevision)
        let published = cache.metrics.publishedCount
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
        session.executor = executor
        executor.generalActions = true
        executor.syntheticWindow = .init(target: target, scope: scope,
            observation: DesktopObservation(bundleID: target.bundle, elements: [], scopeID: UUID()))
        var comparisonNow: ContinuousClock.Instant?
        var scans = 0
        var prompts = 0
        var answered = false
        var captures = 0
        var overlay = false
        var vetoRead = false
        let focus = AXUIElementCreateApplication(pid - 3)
        let otherAXWindow = AXUIElementCreateApplication(pid - 4)
        var conflictingFocusRead = false
        executor.syntheticWindow?.motionScopeRead = { node, key in
            #expect(MotionComparison.deadline != nil)
            if key == kAXFocusedWindowAttribute { return (.success, window) }
            if key == kAXFocusedUIElementAttribute { return (.success, focus) }
            if key == kAXRoleAttribute {
                return (.success, (node == focus ? "AXGroup" : "AXWindow") as CFString)
            }
            if node == focus && key == kAXParentAttribute {
                if scenario == "otherWindowFocus" && answered {
                    conflictingFocusRead = true
                    return (.success, otherAXWindow)
                }
                return (.success, window)
            }
            if overlay && node == window && key == "AXShownMenuUIElement" {
                vetoRead = true
                if scenario == "menuReadError" { return (.cannotComplete, nil) }
                return (.success, replacement)
            }
            return (.attributeUnsupported, nil)
        }
        let recheck = !scenario.hasPrefix("final") && !["original", "replacement", "revoked", "expired", "superseded", "duringScan",
                        "incompleteContainer", "initialPrivacyStop"].contains(scenario)
        let grant = try broker.local("Move the pointer")
        func supersedeWriter() {
            do {
                let next = try broker.local("Another request")
                if scenario == "uncertainWriter" {
                    try broker.consume(next, command: "other", body: Data([2]))
                    broker.returned(next, result: .failure("Unknown"))
                }
                broker.finish(next)
                #expect(broker.hasBlockingReceipts == (scenario == "uncertainWriter"))
            } catch { Issue.record("Writer admission failed: \(error)") }
        }
        stream.syntheticStill = {
            if scenario == "writerDuringCapture" { supersedeWriter() }
            captures += 1
            #expect(prompts == 1)
            if scenario == "overlayDuringCapture" { overlay = true }
            if scenario == "missing" { return nil }
            if scenario == "revokedAfter" { _ = executor.revokeCaptureScope() }
            return CGContext(data: nil, width: scenario == "wrongSize" ? 300 : 800, height: 600,
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        }
        session.reviewPanel.syntheticDecision = { [weak session] request, deadline in
            #expect(MotionComparison.deadline == nil)
            prompts += 1
            defer { answered = true }
            #expect(captures == 0 && scans == 1)
            #expect(request.everyday && request.picture == nil && request.mark == nil)
            #expect(request.detail.contains("screenshot") && request.reason.contains("pointer"))
            guard let session else { return false }
            guard let deadline, let end = session.pendingMotion?.refusal.reviewDeadline,
                  let card = ApprovalCard.native(request) else {
                Issue.record("Missing motion review deadline or card")
                return false
            }
            #expect(deadline == end)
            if scenario == "approve" {
                let started = end - .seconds(30)
                let countdown = ApprovalSession(card, deadline: deadline, now: { started + .seconds(25) }) { _ in }
                countdown.becameVisible()
                #expect(countdown.secondsLeft == 5)
                #expect(countdown.deadline == end)
            }
            switch scenario {
            case "writerDuringReview", "uncertainWriter": supersedeWriter()
            case "duplicateReturn": broker.returned(grant, result: .failure("Late reply"))
            case "overlayDuringReview", "menuReadError": overlay = true
            case "stop": gate.recordStopRequested()
            case "slowApproval": try? await Task.sleep(for: .milliseconds(800))
            case "disconnected": session.connection = nil
            case "newTask": session.activeEntryID = UUID()
            case "correctionDuringReview":
                let panel = PanelConnection(session: session, stopPending: false, mode: .act,
                    openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
                panel.draftText.wrappedValue = "Correct declined draft to Blue"
                _ = panel.perform(.submit(session.draft.text))
                #expect(session.pendingMotion == nil && session.draftCheckTask == nil)
                #expect(session.draft.notice.contains("unavailable"))
            case "motionDuringCorrection": return false
            case "late": try? await Task.sleep(for: .milliseconds(600))
            case "newDraft":
                session.draft.editorText.wrappedValue = "Another task"
                session.draft.notice = "New task"
                await Task.yield()
            case "lostFocus": session.motionComposerFocusChanged(false)
            case "duplicate": _ = session.submitDraft()
            case "outside", "approve", "settlingExpiry":
                var settling = false
                let pointer = ApprovalPointer(detector: detector, window: 42, overlay: nil) { settling = true }
                defer { pointer.cancel() }
                guard let event = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown,
                                          mouseCursorPosition: .zero, mouseButton: .left) else { return false }
                event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: scenario == "outside" ? 43 : 42)
                detector.receive(.leftMouseDown, event, hitTest: { _ in scenario == "outside" ? 43 : 42 })
                #expect(detector.isArmed == (scenario != "outside"))
                let ready = await withCheckedContinuation { continuation in
                    EditReviewPanel.resolve(.allowed, pointer: pointer, requiresRest: true,
                                            deadline: deadline) {
                        continuation.resume(returning: $0)
                    }
                }
                #expect(settling == (scenario != "outside"))
                #expect(ready == (scenario == "approve"))
                return ready
            default: break
            }
            return scenario != "decline"
        }
        executor.syntheticWindow?.motionReader = .init(text: { node, _ in node == window ? "AXWindow" : "AXCanvas" },
            frame: { node in
                node == window ? scope.bounds : CGRect(x: scenario == "offWindow" ? 450 : 20, y: 20, width: 40, height: 40)
            }, parent: { _ in scenario == "reparented" && captures > 0 ? replacement : window }, children: { node, _ in
                if scenario == "incompleteContainer" && node == element { return ([], .unavailable) }
                guard node == window else { return ([], .complete) }
                scans += 1
                #expect(MotionComparison.deadline != nil)
                #expect(consentDeadlines.last == .some(MotionComparison.deadline))
                if scenario == "grew" && captures > 0 { return ([element], .truncated) }
                if scenario == "timeout" && captures > 0 {
                    if let limit = MotionComparison.deadline { comparisonNow = limit }
                }
                if scenario == "duringScan" { gate.recordStopRequested() }
                if scenario == "ambiguous" && captures > 0 { return ([element, replacement], .complete) }
                let swapped = scenario == "replacement" || (scenario == "changed" && captures > 0)
                return ([swapped ? replacement : element], .complete)
            }, acceptsText: { _ in false })
        session.grant = grant
        try #require(session.beginTurn(goal: "Move the pointer", target: target, mode: .drive))
        session.isRunning = true
        session.taskStarted = true
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(
            #"{"cmd_id":"move-task_12345678-c","kind":"visual_act","args":{"operation":"move"}}"#.utf8))
        gate.received(.execute(action))
        try broker.consume(grant, command: action.id, body: Data([1]))
        var veto = DesktopResult.refused("Stopped")
        veto.approved = true
        broker.returned(grant, result: veto)
        session.currentTurn?.record(id: action.id, kind: action.kind, verified: false, certainty: .notSent)
        session.nativeActionPending = true
        executor.generalConsent = { [weak session] in session?.grant == grant && session?.currentTurn != nil }
        var stoppedInPrivacyRead = false
        let refusal = MotionRefusal(target: .init(element: AnyHashable(element), role: "AXCanvas", frame: .zero,
                                                   parents: [AnyHashable(window)]),
            session: "ss", command: action.id, expiry: Date.distantFuture.timeIntervalSince1970,
            frameDeadline: scenario == "expired" ? .now : .now + .milliseconds(500),
            comparisonNow: { late ? .now + .seconds(1) : (comparisonNow ?? .now) },
            editorLimit: scenario == "settlingExpiry" ? .milliseconds(200) :
                (scenario == "late" ? .milliseconds(400) : .seconds(30)),
            sourceCurrent: {
                sourceReads += 1
                finalRead = sourceReads == 2
                approvedRead = answered
                defer { finalRead = false; approvedRead = false }
                let consent = stream.consentIsCurrent
                if (scenario == "initialPrivacyStop" && scans == 1) || (scenario == "approvedPrivacyStop" && answered) {
                    stoppedInPrivacyRead = true
                    gate.recordStopRequested()
                }
                if sampleDuringFocus && answered && !sampled {
                    let deadline = MotionComparison.deadline
                    sampleOnFocus = {
                        #expect(deadline != nil && MotionComparison.deadline == deadline)
                        #expect(gate.isActive)
                        sampled = true
                        let now = Date().timeIntervalSince1970
                        var pixels = [UInt8](repeating: 40, count: 256)
                        if scenario == "approvedFocusDrift" { pixels[0] += 1 }
                        _ = cache.admit(timestamp: now, sample: pixels, motionGrid: Array(repeating: 80, count: 1024),
                                        gridWidth: 32, gridHeight: 32, now: now)
                        #expect((cache.comparisonRevision == revision) == (scenario == "approvedFocusStatic"))
                    }
                }
                return consent
            }, cacheCurrent: { cache.comparisonRevision == revision }) { true }
        var checked = false
        @MainActor final class PassivePanel { var id: UInt32? = 70 }
        let passivePanel = PassivePanel()
        executor.passiveOverlayID = { passivePanel.id }
        let staged = session.stageMotionRefusal(refusal, command: action.id) { [weak session] connection in
            #expect(session?.connection === connection && !checked && prompts == 0 && captures == 0)
            checked = true
            await Task.yield()
            switch scenario {
            case "checkDenied": return false
            case "checkWriter": supersedeWriter()
            case "checkScope": _ = executor.revokeCaptureScope()
            case "checkStop": gate.recordStopRequested()
            case "checkConnection": session?.connection = BrainConnection(authority: gate)
            default: break
            }
            return true
        }
        try #require(staged)
        session.finishNativeAction(executor)
        if scenario == "approve" {
            #expect(executor.passiveOverlayID == nil)
            var visibility = try #require(session.pendingMotion?.visibility)
            visibility.windows = {
                let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
                return [[kCGWindowNumber as String: UInt32(71), kCGWindowOwnerPID as String: getpid(),
                         kCGWindowBounds as String: display.dictionaryRepresentation],
                        [kCGWindowNumber as String: scope.windowID, kCGWindowOwnerPID as String: scope.pid,
                         kCGWindowBounds as String: scope.bounds.dictionaryRepresentation]]
            }
            let point = CGPoint(x: 100, y: 100)
            #expect(!visibility.unobscured(at: point, scope: scope))
            passivePanel.id = 71
            #expect(visibility.unobscured(at: point, scope: scope))
            passivePanel.id = nil
            #expect(!visibility.unobscured(at: point, scope: scope))
        }
        session.motionComposerFocusChanged(true)
        await session.handleServerEvent(try receipt(includeID: scenario != "idless"))
        try #require(!session.nativeActionPending && executor.generalConsent == nil && session.currentTurn == nil)
        try #require(session.grant == nil && !session.taskStarted && !session.isRunning)
        try #require(broker.status(caller: "local", id: grant.id)?.state == .finished)
        if scenario == "idless" {
            #expect(session.statusLine == "Stopped" && session.pendingMotion == nil)
            #expect(prompts == 0 && captures == 0 && scans == 0 && transport.events.isEmpty)
            return
        }
        if scenario == "original" { try await Task.sleep(until: refusal.frameDeadline + .milliseconds(30)) }
        if scenario != "expired" { try key(detector, code: 46, pid: getpid()) }
        session.draft.editorText.wrappedValue = "Move the pointer to that same target"
        if scenario == "revoked" { _ = executor.revokeCaptureScope() }
        if scenario == "superseded" { session.activeEntryID = UUID() }
        consentDeadlines.removeAll()
        if recheck {
            let panel = PanelConnection(session: session, stopPending: false, mode: .act,
                openPip: {}, openHistory: {}, openSettings: {}, hidePip: {}, closePanel: {})
            if scenario == "motionDuringCorrection" {
                session.draftCheckTask = Task { @MainActor in
                    if !Task.isCancelled { Issue.record("stale draft check") }
                }
            }
            let previousCheck = session.draftCheckTask
            _ = panel.perform(.submit(session.draft.text))
            if let previousCheck {
                #expect(previousCheck.isCancelled && session.draftCheckTask == nil)
            }
            #expect(captures == 0)
            let end = ContinuousClock.now + .seconds(3)
            let blockedBeforePanel = scenario.hasPrefix("check")
            while ContinuousClock.now < end && ((!answered && !blockedBeforePanel) || session.pendingMotion != nil) {
                try await Task.sleep(for: .milliseconds(10))
            }
            if blockedBeforePanel {
                #expect(checked && !answered && prompts == 0 && captures == 0 && scans == 1)
                #expect(session.pendingMotion == nil && session.grant == nil && session.currentTurn == nil)
                #expect(gate.lastWriteTimestamp == nil && transport.events.isEmpty)
                return
            }
            #expect(checked && prompts == 1 && answered)
            let rescanned = ["approvedFocusStatic", "approve", "changed", "offWindow", "reparented", "ambiguous", "slowApproval", "grew", "timeout"].contains(scenario)
            let captured = rescanned || ["writerDuringCapture", "missing", "wrongSize", "revokedAfter", "overlayDuringCapture"].contains(scenario)
            #expect(scans == (rescanned ? 2 : 1))
            let verified = ["approve", "slowApproval", "approvedFocusStatic"].contains(scenario)
            #expect(sampled == sampleDuringFocus)
            #expect(stoppedInPrivacyRead == (scenario == "approvedPrivacyStop"))
            #expect(switchObserved == (scenario == "approvedOtherWindow"))
            #expect(vetoRead == overlay)
            #expect(conflictingFocusRead == (scenario == "otherWindowFocus"))
            if (captured || overlay || conflictingFocusRead || switchObserved || sampled) && !verified { #expect(session.draft.notice.contains("unavailable")) }
            if scenario == "late" || scenario == "settlingExpiry" { #expect(session.draft.notice.contains("expired")) }
            #expect(captures == (captured ? 1 : 0))
            #expect(cache.metrics.publishedCount == published)
            #expect(session.draft.notice.contains("Verified") == verified)
            if scenario == "newDraft" {
                #expect(session.draft.text == "Another task" && session.draft.notice == "New task")
            } else if scenario == "approve" {
                _ = panel.perform(.submit(session.draft.text))
                #expect(prompts == 1 && captures == 1 && scans == 2)
                #expect(session.draft.notice.contains("No current target"))
                #expect(!session.draft.isTypedSubmission(session.draft.text))
            }
            #expect(session.pendingMotion == nil && session.grant == nil && session.currentTurn == nil)
            #expect(gate.lastWriteTimestamp == nil && transport.events.isEmpty)
            return
        }
        #expect(!session.submitDraft())
        #expect(MotionComparison.deadline == nil)
        if scenario == "original" {
            #expect(consentDeadlines.count >= 2)
            #expect(!consentDeadlines.contains(nil) && Set(consentDeadlines).count == 1)
        }
        #expect(session.draft.notice.contains("same accessible element was found") == (scenario == "original"))
        #expect(stoppedInPrivacyRead == (scenario == "initialPrivacyStop"))
        #expect(prompts == 0 && captures == 0)
        let finalConsent = scenario.hasPrefix("final") || scenario == "original" || scenario == "initialPrivacyStop"
        #expect(finalScans == (finalConsent ? 1 : 0))
        if scenario == "original" || ["finalOtherWindow", "finalOtherApp", "finalMissingFocus",
                                     "finalFocusStop", "finalFocusRevoke", "finalFocusLate"].contains(scenario) {
            #expect(postScanReads == 1)
        }
        let expected = finalConsent || ["replacement", "duringScan", "incompleteContainer"].contains(scenario) ? 1 : 0
        #expect(scans == expected)
        #expect(!session.sendCommand(session.draft.text, mode: .drive))
        #expect(scans == expected && session.pendingMotion == nil && session.pendingApproval == nil)
        #expect(session.grant == nil && gate.lastWriteTimestamp == nil && transport.events.isEmpty)
    }

    @Test(arguments: ["unapproved", "uncertain", "stopped", "wrongCommand", "duplicate", "otherCaller", "multiple"])
    func brokerRequiresSingleSettledLocalMove(_ scenario: String) throws {
        let home = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let broker = try ExecutionBroker(directory: home)
        let caller = scenario == "otherCaller" ? "external" : "local"
        guard case .accepted(let grant) = try broker.admit(caller: caller, request: "1", body: "Move") else {
            Issue.record("Expected admission")
            return
        }
        if scenario == "multiple" {
            try broker.consume(grant, command: "first", body: Data([0]))
            broker.returned(grant, verified: true)
        }
        let command = "move-task_12345678-c"
        try broker.consume(grant, command: command, body: Data([1]))
        var result = scenario == "uncertain" ? DesktopResult.failure("Unknown") : .refused("Stopped")
        result.approved = scenario != "unapproved"
        broker.returned(grant, result: result)
        let pinned = broker.pinMotionRefusal(grant, command: scenario == "wrongCommand" ? "other" : command)
        #expect(pinned == (scenario == "stopped" || scenario == "duplicate"))
        if pinned {
            #expect(!broker.pinMotionRefusal(grant, command: command))
            #expect(!broker.motionRefusalCurrent(grant.id, finished: true))
        }
        broker.finish(grant, stopped: scenario == "stopped")
        if scenario == "duplicate" { broker.returned(grant, verified: true) }
        #expect(!broker.motionRefusalCurrent(grant.id, finished: true))
        #expect(broker.hasBlockingReceipts == (scenario == "uncertain"))
    }

    @Test func moveCardNamesTheLocalPointAndSeparateDecision() throws {
        let scope = WindowCaptureScope(pid: 100, bundle: "com.example.fixture", windowID: 51,
                                       bounds: CGRect(x: -450, y: 50, width: 300, height: 250))
        let destination = MotionDestination(goal: CGPoint(x: -410, y: 100), scope: scope,
                                            generation: 1, sameHit: { _ in true })
        let question = destination.question
        let card = try #require(ApprovalCard.native(question))
        #expect(card.yes == "Move once" && card.no == "Cancel")
        #expect(card.warnings.contains { $0.contains("(40, 50)") && $0.contains("No click") })
        #expect(card.warnings.contains { $0.contains("local screenshot") && $0.contains("No image") })
        #expect(question.picture == nil && question.mark == nil)
    }

    @Test(arguments: [CGPoint(x: -1220, y: 200), CGPoint(x: -120, y: 780),
                      CGPoint(x: -900, y: 370), CGPoint(x: -1432, y: 40)])
    func offscreenMoveCardClickStartsOneStep(_ goal: CGPoint) async throws {
        let area = CGRect(x: -1440, y: 24, width: 1440, height: 860)
        let bounds = CGRect(x: max(area.minX, goal.x - 75), y: max(area.minY, goal.y - 65), width: 150, height: 130)
        let scope = WindowCaptureScope(pid: 100, bundle: "com.example.fixture", windowID: 51, bounds: bounds)
        let destination = MotionDestination(goal: goal, scope: scope, generation: 1, sameHit: { _ in true })
        let placement = MotionPlacement(goal: goal, bounds: bounds)
        let card = try #require(ApprovalCard.native(destination.question))
        var answer: ApprovalAnswer?
        let session = ApprovalSession(card) { answer = $0 }
        let host = NSHostingView(rootView: ApprovalPanel.view(session: session, motion: placement, area: area))
        let size = host.fittingSize
        host.sizingOptions = []
        host.setFrameSize(size)
        let button = try #require(ApprovalPanel.approvalButton(in: host))
        let origin = try #require(placement.origin(size: size, button: button, visible: area))
        #expect(area.contains(CGRect(origin: origin, size: size)))
        let atEdge = goal.x < area.minX + 10
        let click = CGPoint(x: origin.x + (atEdge ? button.minX + 6 : button.midX),
                            y: origin.y + button.midY)
        #expect(button.offsetBy(dx: origin.x, dy: origin.y).contains(click))
        let cursor = RecordingEventTransport(initialCursor: click)
        session.becameVisible()
        session.sayYes(.realClick)
        try #require(answer == .allowed)
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let revision = try #require(gate.activeRevision)
        let id = UUID(), end = ContinuousClock.now + .seconds(1)
        let pointer = MotionPointer(simulated: cursor)
        let posted = pointer.post(destination) {
            gate.commitOnce(id, revision: revision, deadline: end, expiresAt: Date().timeIntervalSince1970 + 1,
                            replacing: nil)
        }
        let start = try #require(posted)
        let exact = await pointer.arrived(destination, from: start, until: end, current: { true })
        #expect(gate.finishOnce(id, exact: exact, deadline: end))
        #expect(cursor.events.count == 1 && cursor.cursorLocation == goal)
        #expect(placement.origin(size: size, button: button, visible: bounds) == nil)
    }

    @Test func expiredMotionCardDoesNotPresent() async throws {
        let target = try #require(DesktopTarget(pid: .max, bundle: "com.example.canvas", window: AXUIElementCreateApplication(.max)))
        let panel = EditReviewPanel()
        panel.syntheticDecision = { _, _ in Issue.record("Expired card presented"); return true }
        let approved = await panel.confirmAction(MotionRefusal.confirmation(for: target), deadline: .now,
            pointer: { _ in Issue.record("Expired pointer started"); return nil }, current: { true })
        #expect(!approved)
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
        let pending = LiveSessionController.PendingMotion(refusal: refusal, grantID: grant.id, validate: { false },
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

    @Test func stopDuringReviewPrivacyReadVetoesTheStill() throws {
        var reviewing = false
        var authorized = true
        let refusal = MotionRefusal(target: .init(element: 1, role: "AXCanvas", frame: .zero, parents: [2]),
            session: "ss", command: "move-task_12345678-c", expiry: Date.distantFuture.timeIntervalSince1970,
            frameDeadline: .now + .seconds(1.5), sourceCurrent: {
                if reviewing { authorized = false }
                return true
            }) { true }
        let event = try receipt()
        try #require(refusal.acknowledge(event, draft: UUID()))
        let matched = refusal.request("Move the pointer to that same target", typed: true,
                                      draft: UUID(), authorityCurrent: { authorized }, compare: { _ in true })
        try #require(matched)
        reviewing = true
        let valid = refusal.reviewCurrent(authorityCurrent: { authorized }, windowCurrent: { authorized })
        #expect(!authorized && !valid)
        refusal.finishReview()
        #expect(refusal.reviewDeadline == nil)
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
