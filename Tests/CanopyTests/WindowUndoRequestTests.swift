#if DEBUG
import ApplicationServices
import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

/// Loopback transport with synthetic AX geometry. No live window or input.
@MainActor @Suite(.serialized)
struct WindowUndoRequestTests {
    nonisolated private static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]
    enum Outcome: String, CaseIterable {
        case complete, wrongProof, missingWindow, stop
        case firstRejected, uncertain, timeout, disconnect, stopFirst
        case genericCompletion, missingID, wrongID, wrongGrant, missingAck
    }

    @Test(.enabled(if: python != nil, "Requires CANOPY_TEST_BRAIN_PYTHON with Brain dependencies"),
          arguments: Outcome.allCases)
    func twoClicks(_ outcome: Outcome) async throws {
        try await run(outcome)
    }

    enum Typed: String, CaseIterable {
        case background, drive, denyBackground, denyDrive, delayed, expired, stopped, disconnected, consentLost
        var drive: Bool { [.drive, .denyDrive, .delayed, .consentLost].contains(self) }
    }

    @Test(.enabled(if: python != nil, "Requires CANOPY_TEST_BRAIN_PYTHON with Brain dependencies"),
          arguments: Typed.allCases)
    func typedUndo(_ typed: Typed) async throws {
        try await run(.complete, typed: typed)
    }

    private func run(_ outcome: Outcome, typed: Typed? = nil) async throws {
        let peer = Process()
        peer.executableURL = URL(fileURLWithPath: try #require(Self.python))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        peer.arguments = ["-I", root.appending(path: "brain/tests/window_undo_peer.py").path, typed.map { "typed-" + $0.rawValue } ?? outcome.rawValue]
        let pipe = Pipe()
        peer.standardOutput = pipe
        try peer.run()
        defer {
            if peer.isRunning { peer.terminate() }
            peer.waitUntilExit()
        }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let fields = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        try #require(fields.count == 5)
        let port = try #require(Int(fields[0]))
        let scopeID = try #require(UUID(uuidString: fields[4]))
        let sid = fields[1], older = fields[2], newer = fields[3]
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)/v1/session"))
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let folder = FileManager.default.temporaryDirectory.appending(path: domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: folder)
        }
        let window = AXUIElementCreateApplication(pid_t.max)
        let target = try #require(DesktopTarget(pid: pid_t.max, bundle: "com.apple.TextEdit", window: window))
        let broker = try ExecutionBroker(directory: folder)
        let voice = VoiceChoice(defaults: defaults, environment: [:], helper: nil, listMicrophones: { [] })
        let session = LiveSessionController(defaults: defaults, foreground: { target },
                                            voiceChoice: voice, isolatedWriter: broker)
        defer { session.emergencyStop() }
        let mode: BrainExecutionMode = typed?.drive == true ? .drive : .background
        let gate = LiveExecutionAuthority(mode: mode)
        if mode == .drive {
            let admitted = gate.admit(startMonitor: { { true } })
            try #require(admitted)
            session.takeoverDetector = HumanTakeoverDetector(revoking: gate) { _ in }
        } else {
            try #require(gate.admit(detector: nil))
        }
        if typed != nil {
            try #require(session.preferences.update { $0.driveConsent = mode == .drive; $0.confirmations = true })
        }
        let conn = BrainConnection(url: url, authority: gate)
        try await conn.connect(mode: mode, driveConsent: mode == .drive)
        let executor = DesktopActionExecutor(ownerToken: "test-owner", authority: gate)
        executor.isolatedBroker = broker
        let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        func capture(_ bounds: CGRect) -> WindowCaptureScope {
            WindowCaptureScope(pid: target.pid, bundle: target.bundle, windowID: 10, bounds: bounds,
                               display: DisplayGeometry(id: 1, widthPt: 1200, heightPt: 800, scale: 2))
        }
        let scope = capture(frame.offsetBy(dx: 200, dy: 0))
        executor.syntheticWindow = .init(target: target, scope: scope,
                                         observation: .init(bundleID: target.bundle, elements: [], scopeID: scopeID))
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let display = WindowDisplay(cocoaBounds: bounds, visible: bounds, primaryTop: 800, id: 1)
        let history = WindowHistory { .init(displays: [display], focusedWindow: window) }
        executor.windowHistory = history
        let launch = Date(timeIntervalSince1970: 42)
        var actual = frame
        for origin in [older, newer] {
            try #require(history.begin())
            executor.bindObservationScope(capture(actual))
            let before = actual
            actual = before.offsetBy(dx: 100, dy: 0)
            executor.bindObservationScope(capture(actual))
            try #require(history.record(.init(originID: origin, sessionID: sid, window: window,
                pid: target.pid, bundle: target.bundle, original: before, applied: actual, launchedAt: launch, windowID: 10)))
            history.finish()
        }
        var writes = [String]()
        executor.syntheticWindow?.readScope = {
            let fresh = capture(actual)
            if outcome == .missingWindow && writes.count == 2 {
                return WindowCaptureScope(pid: target.pid, bundle: target.bundle, bounds: actual, display: fresh.display)
            }
            return fresh
        }
        executor.syntheticWindow?.press = { action in
            guard history.begin() else { return .refused("Busy") }
            defer { history.finish() }
            guard let change = history.pending(originID: action.args.value, sessionID: sid, window: window,
                pid: target.pid, bundle: target.bundle, frame: actual, launchedAt: launch, windowID: 10),
                gate.commitWrite() else { return .refused("Unexpected origin") }
            actual = change.original
            writes.append(change.originID)
            let receipt = history.verifyRestore(action, sessionID: sid, actual: actual, windowID: 10, authority: gate)
            if outcome == .stopFirst || (outcome == .stop && writes.count == 2) { gate.revoke() }
            return receipt
        }
        session.activeMode = mode
        session.connection = conn
        session.connectionState = .connected
        session.authority = gate
        session.executor = executor
        session.boundTarget = target
        session.setHUDVisible(true)
        session.isRunning = true
        await session.handleServerEvent(.taskUpdated(status: "completed", summary: "Prior placement"))
        try #require(session.canRequestUndo && session.taskView.canUndo)
        var events = await conn.eventStream().makeAsyncIterator()
        guard case .sessionCreated = await events.next() else { Issue.record("No session"); return }
        if let typed {
            var prompts = 0
            session.reviewPanel.syntheticDecision = { [unowned session] request, deadline in
                #expect(deadline == nil)
                prompts += 1
                #expect(request.mark == actual && session.pendingApproval != nil)
                switch typed {
                case .denyDrive, .denyBackground: return false
                case .delayed: try? await Task.sleep(for: .seconds(13))
                case .expired: try? await Task.sleep(for: .seconds(36))
                case .stopped: gate.revoke()
                case .disconnected: await conn.stopAndDisconnect()
                case .consentLost: _ = session.preferences.update { $0.driveConsent = false }
                default: break
                }
                return true
            }
            defer { session.reviewPanel.syntheticDecision = nil }
            try #require(session.reserve("undo", mode: mode))
            try #require(session.beginTurn(goal: "undo", target: target, mode: mode))
            session.isRunning = true
            session.taskStarted = true
            try await conn.sendTextRequest("undo")
            guard case .execute(let restore) = await events.next() else {
                Issue.record("No typed restore")
                return
            }
            try #require(restore.args.value == newer)
            let permit = try #require(restore.permit)
            #expect(permit.expiresAt - permit.issuedAt == 35)
            await session.executeServerAction(restore)
            #expect(prompts == 1)
            #expect(!executor.generalActions && executor.confirmAction == nil)
            let approved = [.background, .drive, .delayed].contains(typed)
            #expect(writes == (approved ? [newer] : []))
            if [.stopped, .disconnected, .consentLost].contains(typed) { return }
            let terminal = try #require(await events.next())
            guard case .taskUpdated(let status, _) = terminal.lifecycleEvent else {
                Issue.record("Missing typed settlement")
                return
            }
            #expect((status == "completed") == approved)
            await session.handleServerEvent(terminal)
            if approved { #expect(session.canRequestUndo && history.hasRecordedPlacement) }
            return
        }
        var previous: ExecutionBroker.Grant?
        for origin in [newer, older] {
            session.requestUndo()
            let grant = try #require(session.grant)
            #expect(grant != previous)
            previous = grant
            session.requestUndo()
            #expect(session.grant == grant)
            guard case .execute(let action) = await events.next() else {
                Issue.record("Missing signed restore")
                return
            }
            try #require(action.args.value == origin)
            try #require(action.permit?.windowID == 10)
            session.taskStarted = true
            let started = ContinuousClock.now
            await session.executeServerAction(action)
            try #require(writes.last == origin)
            // No second request may be admitted between AX readback and settlement.
            #expect(!session.canRequestUndo && !executor.hasRecordedWindowPlacement)
            session.requestUndo()
            #expect(session.grant == grant)
            let stopped = outcome == .stopFirst || (outcome == .stop && origin == older)
            if stopped {
                #expect(gate.hasUnresolvedWrite && !gate.isActive)
                #expect(broker.unresolved.count == 1)
                try await conn.pauseTask()
            }
            let reply = try #require(await events.next())
            if stopped {
                #expect(reply == .statusUpdate("uncertain"))
                session.emergencyStop()
            } else if outcome == .disconnect {
                try #require(reply == .statusUpdate("detached"))
                let lost = try #require(await events.next())
                try #require(lost == .disconnected)
                await session.handleServerEvent(lost)
            } else if outcome == .missingAck {
                try #require(reply == .statusUpdate("withheld"))
                // Keep the socket open. Only the production timeout should stop this turn.
                let deadline = started.advanced(by: .seconds(40))
                while executor.awaitingWindowRestore && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                #expect(started.duration(to: .now) >= .seconds(30))
                #expect(session.statusLine.contains("Undo confirmation timed out"))
                #expect(!executor.awaitingWindowRestore && !session.isRunning)
            } else {
                guard case .taskUpdated(let status, _) = reply.lifecycleEvent else {
                    Issue.record("Missing terminal update")
                    return
                }
                let expected: [Outcome: String] = [.firstRejected: "unverified", .timeout: "timeout",
                    .uncertain: "failed", .genericCompletion: "completed"]
                let rejected = origin == older && [.wrongProof, .missingWindow].contains(outcome)
                try #require(status == (expected[outcome] ?? (rejected ? "unverified" : "verified")))
                if outcome == .wrongGrant {
                    guard case .windowRestoreVerified(let command, _) = reply else {
                        Issue.record("Expected a verified restore")
                        return
                    }
                    try #require(command == action.id)
                    broker.finish(grant)
                    let replacement = try broker.local("unrelated")
                    try #require(replacement != grant)
                    session.grant = replacement
                }
                await session.handleServerEvent(reply)
            }
            if origin == newer && ![.complete, .stop, .wrongProof, .missingWindow].contains(outcome) {
                // Neither a late success nor a second click may resurrect A.
                #expect(!session.canRequestUndo && !session.taskView.canUndo)
                await session.handleServerEvent(.windowRestoreVerified(command: action.id, summary: "Late"))
                session.requestUndo()
                #expect(session.grant == nil && !session.canRequestUndo)
                #expect(writes == [newer] && !history.hasRecordedPlacement)
                await conn.stopAndDisconnect()
                return
            }
            if origin == newer && outcome == .complete {
                let duplicate = try #require(await events.next())
                try #require(duplicate == reply)
                await session.handleServerEvent(duplicate)
                #expect(session.grant == nil && writes == [newer])
            }
            #expect(session.canRequestUndo == (origin == newer))
            if origin == older && outcome == .complete {
                let goal = "Inspect the window"
                try #require(session.reserve(goal, mode: .background))
                try #require(session.beginTurn(goal: goal, target: target, mode: .background))
                let unrelated = try #require(session.grant)
                let turn = try #require(session.currentTurn)
                session.isRunning = true
                session.taskStarted = true
                let late = try #require(await events.next())
                try #require(late == reply)
                await session.handleServerEvent(late)
                #expect(session.currentTurn === turn && session.grant == unrelated)
                #expect(session.taskStarted && session.isRunning && !session.canRequestUndo)
            }
        }
        #expect(writes == [newer, older])
        #expect(actual == frame && !history.hasRecordedPlacement)
        await conn.stopAndDisconnect()
    }
}
#endif
