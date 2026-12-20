import AppKit
import Foundation
import Testing
@testable import CanopyBrainClient

/// Real transport and instant command routing. The only receiver is a private,
/// windowless AppKit control. Never instantiate a desktop executor in this test.
@MainActor
struct AssistantDispatchTests {
    nonisolated private static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]

    @Test(.enabled(if: python != nil, "Set CANOPY_TEST_BRAIN_PYTHON to a Python with the brain dependencies"))
    func previewAndSignedLocalDispatch() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let token = BrainProcessManager.generateOwnerToken()
        let server = Process()
        server.executableURL = URL(fileURLWithPath: try #require(Self.python))
        server.currentDirectoryURL = scratch
        server.environment = ["HOME": scratch.path, "CANOPY_OWNER_TOKEN": token,
                              "PYTHONPATH": root.appending(path: "brain/src").path]
        server.arguments = ["-B", "-s", "-c", """
        import asyncio, os, pathlib, signal, websockets
        signal.alarm(60)
        from canopy_brain.server import CanopyBrainServer

        async def serve():
            brain = CanopyBrainServer(owner_token=os.environ["CANOPY_OWNER_TOKEN"], local_only=True)
            async with websockets.serve(brain.handle_connection, "127.0.0.1", 0) as listener:
                pathlib.Path("bound").write_text(str(listener.sockets[0].getsockname()[1]))
                os.replace("bound", "port")
                await asyncio.Future()

        asyncio.run(serve())
        """]
        try server.run()
        defer {
            if server.isRunning { server.terminate() }
            server.waitUntilExit()
        }

        let portFile = scratch.appending(path: "port")
        for _ in 0..<600 {
            if !server.isRunning || FileManager.default.fileExists(atPath: portFile.path) { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let rawPort = try String(contentsOf: portFile, encoding: .utf8)
        let port = try #require(UInt16(rawPort))
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)/v1/session"))
        for scenario in Scenario.allCases {
            let gate = LiveExecutionAuthority(mode: scenario == .preview ? .dryRun : .background)
            try #require(gate.admit(detector: nil))
            let client = BrainConnection(url: url, ownerToken: token, authority: gate)
            do {
                try await exercise(scenario, client: client, gate: gate, token: token)
            } catch {
                await client.stopAndDisconnect()
                throw error
            }
            await client.stopAndDisconnect()
            #expect(!gate.isActive)
        }
    }

    private enum Scenario: String, CaseIterable {
        case preview, completed, unverified
    }

    private func exercise(_ scenario: Scenario, client: BrainConnection,
                          gate: LiveExecutionAuthority, token: String) async throws {
        let target = "dev.canopy.test.ScrollFixture"
        let control = NSScroller(frame: NSRect(x: 0, y: 0, width: 16, height: 400))
        control.doubleValue = 0
        func snapshot() -> AXElementSnapshot {
            AXElementSnapshot(ref: 1, role: "AXScrollBar", label: "Vertical",
                              frame: [0, 0, 16, 400], value: String(control.doubleValue))
        }
        var permits = LocalPermitGuard()
        var started = false
        try await client.connect(mode: gate.mode, reportTaskStarts: true, localOnly: true)
        let session = try #require(await client.sessionID)
        let events = await client.eventStream()
        try await client.sendAXElements([snapshot()], activeApp: target)
        try await client.sendTextRequest("scroll down")
        for await event in events {
            switch event.lifecycleEvent {
            case .taskStarted(let mode, let app):
                try #require(!started && mode == gate.mode && app == target)
                started = true
            case .execute(let action):
                try #require(started && gate.mode == .background && control.doubleValue == 0)
                try #require(action.kind == "scroll" && action.args.dx == 0)
                let dy = try #require(action.args.dy)
                try #require(dy < 0)
                let authorized = permits.authorize(action, ownerToken: token, sessionID: session,
                    bundleID: target, now: Date().timeIntervalSince1970, authority: gate)
                try #require(authorized && gate.commitWrite())
                control.doubleValue = -Double(dy) / 2000
                try #require(control.doubleValue > 0)
                gate.verified()
                // An acknowledgment alone must not count as verified progress.
                if scenario == .completed {
                    try await client.sendAXElements([snapshot()], activeApp: target, after: action.id)
                }
                try await client.sendActionResult(id: action.id, result: .success("Fixture scrolled down"))
            case .taskUpdated(let status, _):
                #expect(started)
                #expect(status == scenario.rawValue)
                #expect((control.doubleValue > 0) == (gate.mode == .background))
                return
            case .sessionCreated, .budgetUpdate, .statusUpdate: continue
            default:
                Issue.record("Unexpected event: \(event)")
                return
            }
        }
        Issue.record("Connection closed before task result")
    }
}
