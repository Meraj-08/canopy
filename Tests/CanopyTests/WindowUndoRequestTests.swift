#if DEBUG
import ApplicationServices
import CryptoKit
import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

/// Loopback transport with synthetic AX geometry. No live window or input.
@MainActor @Suite(.serialized)
struct WindowUndoRequestTests {
    nonisolated private static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]
    private func signed(_ origin: String, bundle: String) throws -> DesktopAction {
        func sign(_ bytes: Data) -> String {
            HMAC<SHA256>.authenticationCode(for: bytes, using: SymmetricKey(data: Data("fixture".utf8)))
                .map { String(format: "%02x", $0) }.joined()
        }
        let now = Date().timeIntervalSince1970.rounded(.down)
        let expires = now + 8
        let expiry = String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), expires)
        let id = "restore-" + origin
        let signature = sign(Data("permit-\(id)|ss|\(id)|\(bundle)|1|\(expiry)".utf8))
        let permit: [String: Any] = [
            "session_id": "ss", "permit_id": "permit-" + id, "cmd_id": id, "target_app": bundle,
            "issued_at": now, "expires_at": expires, "frame_seq": 1, "signature": signature
        ]
        func decode(_ proof: String) throws -> DesktopAction {
            let wire: [String: Any] = ["cmd_id": id, "kind": "move_window",
                                       "args": ["app": "TextEdit", "position": "undo", "value": origin],
                                       "permit": permit, "action_proof": proof]
            return try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
        }
        return try decode(sign(decode("").signedContent(signature: signature)))
    }

    @Test(.enabled(if: python != nil, "Requires CANOPY_TEST_BRAIN_PYTHON with websockets"),
          arguments: [false, true])
    func twoClicks(_ stop: Bool) async throws {
        let peer = Process()
        peer.executableURL = URL(fileURLWithPath: try #require(Self.python))
        peer.arguments = ["-I", "-c", """
        import asyncio, signal, websockets, json
        signal.alarm(20)
        async def handshake(ws):
            await ws.recv()
            await ws.send('{"type":"session.created","session":"ss","data":{"local_only":true}}')
            async def status(text):
                await ws.send(json.dumps(dict(type='status', session='ss', data=dict(text=text))))
            for origin in ['B','A']:
                request=json.loads(await ws.recv())
                assert request['type']=='undo.request' and request['session']=='ss', request
                await status(origin)
                async for raw in ws:
                    event=json.loads(raw)
                    assert event['type']!='undo.request', event
                    if event['type']=='action.result':
                        r=event['data']
                        assert r['cmd_id']=='restore-'+origin and r['approved'] and r['verified'] and r['ok'],r
                        assert r['dispatch_certainty']=='observed_effect',r
                        assert r['evidence']=='AX original window position and size restored',r
                        await status('verified')
                        break
            await ws.wait_closed()
        async def main():
            async with websockets.serve(handshake, "127.0.0.1", 0) as server:
                print(server.sockets[0].getsockname()[1], flush=True)
                await asyncio.Future()
        asyncio.run(main())
        """]
        let pipe = Pipe()
        peer.standardOutput = pipe
        try peer.run()
        defer {
            if peer.isRunning { peer.terminate() }
            peer.waitUntilExit()
        }
        let line = String(decoding: pipe.fileHandleForReading.availableData, as: UTF8.self)
        let port = try #require(Int(line.trimmingCharacters(in: .whitespacesAndNewlines)))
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
        let executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
        executor.isolatedBroker = broker
        let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        let scope = WindowCaptureScope(pid: pid_t.max, bundle: target.bundle, windowID: 10, bounds: frame,
            display: DisplayGeometry(id: 1, widthPt: 1200, heightPt: 800, scale: 2))
        executor.syntheticWindow = .init(target: target, scope: scope,
                                         observation: .init(bundleID: target.bundle, elements: []))
        let bounds = CGRect(x: 0, y: 0, width: 1200, height: 800)
        let display = WindowDisplay(cocoaBounds: bounds, visible: bounds, primaryTop: 800, id: 1)
        let history = WindowHistory { .init(displays: [display], focusedWindow: window) }
        executor.windowHistory = history
        let launch = Date(timeIntervalSince1970: 42)
        var actual = frame
        for origin in ["A", "B"] {
            try #require(history.begin())
            let before = actual
            actual = before.offsetBy(dx: 100, dy: 0)
            try #require(history.record(.init(originID: origin, sessionID: "ss", window: window,
                pid: target.pid, bundle: target.bundle, original: before, applied: actual, launchedAt: launch, windowID: 10)))
            history.finish()
        }
        var writes = [String]()
        executor.syntheticWindow?.press = { action in
            guard history.begin() else { return .refused("Busy") }
            defer { history.finish() }
            guard let change = history.pending(originID: action.args.value, sessionID: "ss", window: window,
                pid: target.pid, bundle: target.bundle, frame: actual, launchedAt: launch, windowID: 10),
                gate.commitWrite() else { return .refused("Unexpected origin") }
            actual = change.original
            writes.append(change.originID)
            let receipt = history.verifyRestore(action, sessionID: "ss", actual: actual, windowID: 10, authority: gate)
            if stop && writes.count == 2 { gate.revoke() }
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
        for origin in ["B", "A"] {
            session.requestUndo()
            let grant = try #require(session.grant)
            #expect(grant != previous)
            previous = grant
            session.requestUndo()
            #expect(session.grant == grant)
            guard case .statusUpdate(let received) = await events.next(), received == origin else {
                Issue.record("Missing Undo request")
                return
            }
            session.taskStarted = true
            let action = try signed(origin, bundle: target.bundle)
            await session.executeServerAction(action)
            try #require(writes.last == origin)
            if stop && origin == "A" {
                #expect(gate.hasUnresolvedWrite && !gate.isActive)
                #expect(broker.unresolved.count == 1)
                break
            }
            guard case .statusUpdate("verified") = await events.next() else {
                Issue.record("Unconfirmed receipt")
                return
            }
            await session.handleServerEvent(.taskUpdated(status: "verified", summary: "Restored"))
            #expect(session.canRequestUndo == (origin == "B"))
        }
        #expect(writes == ["B", "A"])
        #expect(actual == frame && !history.hasRecordedPlacement)
        await conn.stopAndDisconnect()
    }
}
#endif
