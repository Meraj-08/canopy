import CoreGraphics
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

    var posted: Bool { (["ok", "moveBoundary", "moveUnknown"].contains(scenario) || scenario.hasPrefix("moveDelivery")) }

    func settle(_ result: DesktopResult, executor: DesktopActionExecutor,
                broker: ExecutionBroker, grant: ExecutionBroker.Grant, stream: WindowFrameStream,
                reviewHits: @escaping () -> Int, changeHit: @escaping () -> Void) async throws {
        var witness: MotionReference?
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
                    witness = reference
                    return reference.matches(window: 51, limit: 2, current: { true },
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
                #expect(confirmed == (scenario == "ok" || scenario.hasPrefix("move")))
                #expect(!(await refusal.checkConnection(client)))
                if confirmed {
                    let cursor = RecordingEventTransport(initialCursor: .zero)
                    if scenario == "moveUnknown" { cursor.onPost = { _, _ in cursor.cursorLocation.x += 3 } }
                    var decisions = 0, captures = 0
                    let revision = try #require(authority.activeRevision)
                    let reference = try #require(witness)
                    let deadline = try #require(refusal.reviewDeadline)
                    let current: @MainActor @Sendable () -> Bool = {
                        refusal.reviewCurrent(authorityCurrent: {
                            broker.motionWriterCurrent(grant.id) &&
                                refusal.writerCurrent(authority, revision: revision)
                        }, windowCurrent: { stream.consentIsCurrent })
                    }
                    func scan(_ nodes: [Int]) -> Bool {
                        reference.matches(window: 51, limit: 4, current: current,
                            readRole: { $0 == 51 ? "AXWindow" : "AXCanvas" }, parent: { _ in 51 },
                            children: { node, _ in (node == 51 ? nodes : [], .complete) })
                    }
                    stream.syntheticStill = {
                        captures += 1
                        #expect(captures == decisions + 1)
                        return CGContext(data: nil, width: 600, height: 500, bitsPerComponent: 8,
                            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
                    }
                    defer { stream.syntheticStill = nil }
                    try #require(await stream.checkMotionStill(until: deadline, current: current) { _ in scan([1]) })
                    @MainActor final class PassivePanel { var id: UInt32? = 72 }
                    let panel = PassivePanel()
                    var visibility = MotionVisibility { panel.id }
                    var samples = 0
                    visibility.windows = {
                        samples += 1
                        let display = CGRect(x: -1440, y: 0, width: 1440, height: 900)
                        var target = CGRect(x: -450, y: 50, width: 300, height: 250)
                        func row(_ id: UInt32, _ pid: pid_t, _ bounds: CGRect) -> [String: Any] {
                            [kCGWindowNumber as String: id, kCGWindowOwnerPID as String: pid,
                             kCGWindowBounds as String: bounds.dictionaryRepresentation]
                        }
                        if samples == 4 {
                            #expect(reviewHits() == 3 && MotionComparison.deadline != nil)
                            if scenario == "moveVisibilityShift" { target.origin.x += 10 }
                            if scenario == "moveVisibilityResize" { target.size.height -= 10 }
                            #expect(target.contains(CGPoint(x: -410, y: 100)))
                            if scenario == "moveVisibilityStop" { authority.recordStopRequested() }
                            if scenario == "moveVisibilityCancel" { withUnsafeCurrentTask { $0?.cancel() } }
                            if scenario == "moveVisibilityLate" { Thread.sleep(forTimeInterval: 0.76) }
                        }
                        var window = row(51, 100, target)
                        if samples == 4 {
                            if scenario == "moveVisibilityMissing" { window[kCGWindowBounds as String] = nil }
                            if scenario == "moveVisibilityInvalid" { window[kCGWindowBounds as String] = ["X": 0] }
                        }
                        if scenario == "moveBoundary" { return [window] }
                        var rows = [row(decisions == 0 ? 72 : 73, getpid(), display)]
                        if (scenario == "movePanelCover" && samples == 3) ||
                            (scenario == "moveHitCover" && reviewHits() == 3) {
                            rows.append(row(74, 101, display))
                        }
                        return rows + [window]
                    }
                    var deliveryTask: Task<Void, Never>?
                    var request: Task<DraftCorrectionReview.Outcome?, Never>?
                    func move() async -> DraftCorrectionReview.Outcome? {
                        await refusal.reviewMove(connection: client, broker: broker, original: grant.id,
                            gate: authority, visibility: visibility, current: current, decide: { question, placement in
                                let button = CGRect(x: 20, y: 20, width: 100, height: 34)
                                guard let origin = placement.origin(size: CGSize(width: 440, height: 300),
                                    button: button, visible: CGRect(x: -500, y: 0, width: 500, height: 400)) else {
                                    Issue.record("No eligible approval click")
                                    return false
                                }
                                cursor.cursorLocation = CGPoint(x: origin.x + button.midX, y: origin.y + button.midY)
                                if scenario == "moveBoundary" || scenario == "moveFar" {
                                    let x = scenario == "moveBoundary" ? -362.0 : -361.99
                                    cursor.cursorLocation = CGPoint(x: x, y: 100)
                                    #expect(button.offsetBy(dx: origin.x, dy: origin.y).contains(cursor.cursorLocation))
                                }
                                if scenario.hasPrefix("moveDelivery") {
                                    let start = cursor.cursorLocation
                                    cursor.onPost = { _, _ in
                                        cursor.cursorLocation = start
                                        deliveryTask = Task { @MainActor in
                                            #expect(broker.motionWriterCurrent(grant.id))
                                            #expect((try? broker.local("competing")) == nil)
                                            if scenario == "moveDeliveryScope" { _ = executor.revokeCaptureScope() }
                                            if scenario == "moveDeliveryCancel" { request?.cancel() }
                                            if scenario == "moveDeliveryLate" { try? await Task.sleep(for: .milliseconds(160)) }
                                            if scenario == "moveDeliveryStop" { authority.recordStopRequested() }
                                            if scenario == "moveDeliveryTakeover" { authority.revoke() }
                                            if scenario != "moveDeliveryMissing" { cursor.cursorLocation = placement.goal }
                                        }
                                    }
                                }
                                decisions += 1
                                if scenario != "movePanelStale" { panel.id = scenario == "movePanelNil" ? nil : 73 }
                                #expect(question.title == MotionPointer.title && question.picture == nil)
                                #expect(question.reason.contains("local screenshot"))
                                return scenario != "moveCancel"
                            }, capture: {
                                await stream.checkMotionStill(until: deadline, current: current) { _ in
                                    changeHit()
                                    if scenario == "moveRevoked" { _ = executor.revokeCaptureScope() }
                                    return scan(scenario == "moveChanged" ? [2] : [1])
                                }
                            }, compare: {
                                if scenario == "moveStop" { authority.recordStopRequested() }
                                if scenario == "moveTakeover" { authority.revoke() }
                                if scenario == "moveWriter" { #expect((try? broker.local("competing")) == nil) }
                                return scan(scenario == "moveFinal" ? [1, 2] : [1]) && scenario != "moveWriter"
                            }, pointer: MotionPointer(simulated: cursor))
                    }
                    request = Task { @MainActor in await move() }
                    let outcome = await request?.value
                    await deliveryTask?.value
                    request = nil
                    if scenario == "movePanelCover" { #expect(samples == 3) }
                    if posted || scenario == "moveHitCover" || scenario.hasPrefix("moveVisibility") {
                        #expect(samples == 4)
                    }
                    let verified = ["ok", "moveBoundary", "moveDelivery"].contains(scenario)
                    let uncertain = posted && !verified
                    #expect(outcome == (verified ? .verified : uncertain ? .uncertain : .notSent))
                    if scenario == "moveLate" { try await Task.sleep(for: .milliseconds(600)) }
                    #expect(await move() == nil)
                    #expect(decisions == 1 && captures == (scenario == "moveCancel" ? 1 : 2))
                    #expect(cursor.events.count == (posted ? 1 : 0))
                    if case .mouseMoved(let point, _) = cursor.events.first {
                        #expect(point == CGPoint(x: -410, y: 100))
                    } else { #expect(!posted) }
                    cursor.onPost = nil
                    #expect(broker.hasBlockingReceipts == uncertain)
                    #expect(authority.hasUnresolvedWrite == uncertain)
                    #expect(broker.status(caller: "local", id: grant.id)?.state == .finished)
                }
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
          arguments: ["ok", "moveBoundary", "moveUnknown", "moveDelivery", "moveDeliveryStop",
                      "moveDeliveryScope", "moveDeliveryCancel", "moveDeliveryLate",
                      "moveVisibilityMissing", "moveVisibilityInvalid",
                      "moveVisibilityShift", "moveVisibilityResize",
                      "moveVisibilityStop", "moveVisibilityCancel", "moveVisibilityLate",
                      "moveHitCover", "movePanelCover", "movePanelStale", "movePanelNil",
                      "moveDeliveryTakeover", "moveDeliveryMissing", "moveFar", "movePeer", "moveLate", "moveTamper",
                      "moveReplay", "moveDisconnect", "moveCancel", "moveChanged", "moveFinal", "moveStop",
                      "moveTakeover", "moveWriter", "moveHitStop", "moveHitStall", "moveGeometry", "moveCovered", "moveRevoked", "peer", "invalid", "superseded", "legacy", "wrong", "session", "number",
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
        #expect(dispatched)
        #expect((gate.lastWriteTimestamp != nil) == (["ok", "moveBoundary", "moveUnknown"].contains(scenario) || scenario.hasPrefix("moveDelivery")))
        await client.stopAndDisconnect(preservingTask: true)
        server.waitUntilExit()
        #expect(server.terminationStatus == 0)
    }
}
