import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct MotionLoopback {
    let client: BrainConnection
    let authority: LiveExecutionAuthority
    let token: String
    let session: String
    let action: DesktopAction
    let scenario: String
    let scratch: URL
    let events: AsyncStream<BrainServerEvent>

    func settle(_ result: DesktopResult, executor: DesktopActionExecutor,
                broker: ExecutionBroker, grant: ExecutionBroker.Grant) async throws {
        let refusal = try #require(MotionRefusal(executor: executor, action: action, result: result,
                                                  session: session, grant: grant))
        try #require(broker.pinMotionRefusal(grant, command: action.id))
        try await client.sendActionResult(id: action.id, result: result)
        for await event in events {
            switch event {
            case .plannerResult("failed", _, let receipt):
                #expect((receipt != nil) == (scenario != "invalid"))
                let accepted = refusal.acknowledge(event, draft: UUID())
                #expect(accepted == (scenario != "invalid"))
                broker.finish(grant)
                if scenario == "superseded" { broker.finish(try broker.local("Other request")) }
                let matched = refusal.request("Move the pointer to that same target", typed: true, draft: UUID(),
                    authorityCurrent: { broker.motionRefusalCurrent(grant.id, finished: true) }) { reference in
                    reference.matches(window: 51, limit: 2, current: { true },
                        readRole: { $0 == 51 ? "AXWindow" : "AXCanvas" }, parent: { _ in 51 },
                        children: { node, _ in (node == 51 ? [scenario == "target" ? 2 : 1] : [], .complete) })
                }
                #expect(matched == !["invalid", "superseded", "target"].contains(scenario))
                if !matched { return }
            case .budgetUpdate where refusal.reviewDeadline != nil:
                let check = Task { await refusal.checkConnection(client) }
                if ["stop", "scope", "replacement"].contains(scenario) {
                    let end = ContinuousClock.now + .seconds(2)
                    while !FileManager.default.fileExists(atPath: scratch.appending(path: "pending").path) {
                        try #require(ContinuousClock.now < end)
                        try await Task.sleep(for: .milliseconds(5))
                    }
                    switch scenario {
                    case "stop": authority.recordStopRequested()
                    case "scope": _ = executor.revokeCaptureScope()
                    default:
                        let next = try JSONDecoder().decode(DesktopAction.self, from: Data(
                            #"{"cmd_id":"replacement","kind":"visual_act","args":{"operation":"move"}}"#.utf8))
                        authority.received(.execute(next))
                    }
                    try Data().write(to: scratch.appending(path: "release"))
                }
                let confirmed = await check.value
                #expect(confirmed == (scenario == "ok"))
                #expect(!(await refusal.checkConnection(client)))
                refusal.finishReview()
                return
            case .error(let message): Issue.record("Brain error: \(message)"); return
            default: continue
            }
        }
        Issue.record("Missing terminal receipt")
    }
}

@MainActor
@Suite(.serialized)
struct MotionLoopbackTests {
    private nonisolated static let python = ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"]

    @Test(.enabled(if: python != nil, "Requires the brain test environment"),
          arguments: ["ok", "peer", "invalid", "superseded", "legacy", "wrong", "session", "number",
                      "extra", "replay", "disconnect", "missing", "target", "stop", "scope", "replacement"])
    func joined(_ scenario: String) async throws {
        let tests = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let scratch = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let token = BrainProcessManager.generateOwnerToken()
        let server = Process()
        let port = Pipe()
        server.standardOutput = port
        server.currentDirectoryURL = scratch
        server.environment = ["HOME": scratch.path, "CANOPY_OWNER_TOKEN": token,
                              "PYTHONPATH": tests.deletingLastPathComponent().appending(path: "brain/src").path]
        server.executableURL = URL(fileURLWithPath: try #require(Self.python))
        server.arguments = ["-Bs", tests.appending(path: "Fixtures/motion_loopback.py").path, scenario]
        try server.run()
        defer { if server.isRunning { server.terminate() } }
        let line = String(decoding: port.fileHandleForReading.availableData, as: UTF8.self)
        let number = try #require(UInt16(line.trimmingCharacters(in: .whitespacesAndNewlines)))
        let url = try #require(URL(string: "ws://127.0.0.1:\(number)/v1/session"))
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let client = BrainConnection(url: url, ownerToken: token, authority: gate)
        try await client.connect(mode: .drive, driveConsent: true, reportTaskStarts: true, refreshVoice: true,
                                 generalActions: true, screenAuthorized: true, localOnly: true,
                                 integrationMode: .canopyUsesPlanner)
        let sid = try #require(await client.sessionID)
        let events = await client.eventStream()
        let app = "com.example.fixture"
        let binding = CaptureGrantBinding(captureGeneration: 1, windowID: 51, displayID: 101,
            displayScale: 2, windowBounds: [-450, 50, 300, 250], mediaRequirement: .imageRequired)
        try await client.sendAXElements([], activeApp: app, binding: binding, screenAuthorized: true,
            windowShared: true, observation: DesktopObservation(bundleID: app, elements: [], scopeID: UUID()))
        try await client.sendScreenFrame(jpeg: Data([1]), seq: 1)
        try await client.sendTextRequest("Move the pointer to the Custom surface")
        var dispatched = false
        for await event in events {
            if case .execute(let action) = event {
                dispatched = true
                let loopback = MotionLoopback(client: client, authority: gate, token: token, session: sid,
                                              action: action, scenario: scenario, scratch: scratch, events: events)
                try await NativeGateTests().dispatchFixture("move_read_ack", loopback: loopback)
                break
            }
            if case .error(let message) = event { Issue.record("Brain error: \(message)"); break }
            if case .plannerResult(_, let summary, _) = event { Issue.record("No command: \(summary)"); break }
        }
        #expect(dispatched && gate.lastWriteTimestamp == nil)
        await client.stopAndDisconnect(preservingTask: true)
        server.waitUntilExit()
        #expect(server.terminationStatus == 0)
    }
}
