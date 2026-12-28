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
    enum Outcome: String, CaseIterable { case complete, firstRejected, genericCompletion, wrongProof, missingWindow, stop }

    @Test(.enabled(if: python != nil, "Requires CANOPY_TEST_BRAIN_PYTHON with Brain dependencies"),
          arguments: Outcome.allCases)
    func twoClicks(_ outcome: Outcome) async throws {
        let peer = Process()
        peer.executableURL = URL(fileURLWithPath: try #require(Self.python))
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        peer.arguments = ["-I", root.appending(path: "brain/tests/window_undo_peer.py").path, outcome.rawValue]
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
        let gate = LiveExecutionAuthority(mode: .background)
        try #require(gate.admit(detector: nil))
        let conn = BrainConnection(url: url, authority: gate)
        try await conn.connect(mode: .background)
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
            if outcome == .stop && writes.count == 2 { gate.revoke() }
            return receipt
        }
        session.activeMode = .background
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
            await session.executeServerAction(action)
            try #require(writes.last == origin)
            if outcome == .stop && origin == older {
                #expect(gate.hasUnresolvedWrite && !gate.isActive)
                #expect(broker.unresolved.count == 1)
                try await conn.pauseTask()
            }
            guard case .statusUpdate(let status) = await events.next() else {
                Issue.record("Missing Brain settlement")
                return
            }
            if outcome == .firstRejected || outcome == .genericCompletion {
                try #require(status == (outcome == .firstRejected ? "unverified" : "verified"))
                let reported = outcome == .genericCompletion ? "completed" : status
                await session.handleServerEvent(.taskUpdated(status: reported, summary: "Check the window"))
                #expect(!session.canRequestUndo && !session.taskView.canUndo)
                session.requestUndo()
                #expect(session.grant == nil)
                #expect(writes == [newer] && !history.hasRecordedPlacement)
                await conn.stopAndDisconnect()
                return
            }
            if origin == older && outcome != .complete {
                #expect(status == (outcome == .stop ? "uncertain" : "unverified"))
                break
            }
            try #require(status == "verified")
            await session.handleServerEvent(.taskUpdated(status: status, summary: "Restored"))
            #expect(session.canRequestUndo == (origin == newer))
        }
        #expect(writes == [newer, older])
        #expect(actual == frame && !history.hasRecordedPlacement)
        await conn.stopAndDisconnect()
    }
}
#endif
