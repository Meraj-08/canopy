import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

/// Stop against the real driver and dispatcher. A fake transport records every event.
@MainActor
@Suite("Stop releases held input", .serialized)
struct StopReleaseTests {
    private static let modifiers = ["ctrl", "alt", "shift", "cmd"]
    private let bounds = CGRect(x: 0, y: 0, width: 600, height: 400)

    private func target(_ window: UInt32) -> InputTargetIdentity {
        InputTargetIdentity(bundleID: "com.example.fixture", pid: 100, windowID: window, windowBounds: bounds,
                            displayID: 101, captureGeneration: 1)
    }

    private func authority() throws -> LiveExecutionAuthority {
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        return gate
    }

    private func name(_ event: NativeEventRecord) -> String {
        switch event {
        case .keyDown(let code, _, _): "key down \(code)"
        case .keyUp(let code, _, _): "key up \(code)"
        case .mouseDown(let button, _, _, _), .mouseDownModified(let button, _, _, _, _): "\(button) down"
        case .mouseUp(let button, _, _, _), .mouseUpModified(let button, _, _, _, _): "\(button) up"
        case .mouseDragged(let button, _, _), .mouseDraggedModified(let button, _, _, _): "\(button) drag"
        case .mouseMoved: "move"
        case .scrollWheel, .scrollWheelModified: "scroll"
        case .unicodeScalar: "text"
        }
    }

    private func drag(_ driver: LiveCGEventDriver, _ gate: LiveExecutionAuthority,
                      modifiers: [String] = []) async -> NativeInputOutcome {
        await driver.dragAndDrop(
            DragAndDropRequest(sourceTarget: target(51), destinationTarget: target(51),
                               startPoint: CGPoint(x: 40, y: 40), endPoint: CGPoint(x: 300, y: 200),
                               modifiers: modifiers, speed: .quick),
            authority: gate, verifySourceTarget: { target(51) })
    }

    private func canvas(_ operation: CanvasOperation, _ driver: LiveCGEventDriver, _ gate: LiveExecutionAuthority,
                        live: @MainActor () -> Bool = { true }) async -> NativeInputOutcome {
        await driver.performCanvas(
            CanvasRequest(surface: CanvasSurface(target: target(51), canvasBounds: bounds), operation: operation),
            authority: gate, verifyTarget: { live() ? target(51) : nil }, confirm: { _ in true })
    }

    @Test(arguments: ["click", "scroll", "drag", "resize", "draw"])
    func revokeAfterTheFirstModifierPostsOnlyItsRelease(_ gesture: String) async throws {
        let gate = try authority()
        let transport = RecordingEventTransport()
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false)
        transport.onPost = { event, _ in if case .keyDown = event { gate.revoke() } }
        let start = CGPoint(x: 40, y: 40), end = CGPoint(x: 300, y: 200)
        let outcome: NativeInputOutcome
        switch gesture {
        case "click":
            outcome = await driver.click(MouseClickRequest(target: target(51), point: start, modifiers: Self.modifiers),
                                         authority: gate, verifyTarget: { target(51) })
        case "scroll":
            outcome = await driver.smoothScroll(SmoothScrollRequest(target: target(51), dx: 0, dy: 90, modifiers: Self.modifiers),
                                                authority: gate, verifyTarget: { target(51) })
        case "drag": outcome = await drag(driver, gate, modifiers: Self.modifiers)
        case "resize":
            outcome = await canvas(.resize(handleStart: start, handleEnd: end, modifiers: Self.modifiers, speed: .quick), driver, gate)
        default:
            outcome = await canvas(.dragDraw(points: [start, end], modifiers: Self.modifiers), driver, gate)
        }
        #expect(!outcome.ok && outcome.stepsExecuted == 0)
        #expect(transport.events.map(name) == ["key down 59", "key up 59"])
        #expect(driver.releaseAllHeldInputs() == 0)
    }

    /// Parks the dispatcher in its pause after an event, then stops from outside it.
    private func dispatchDrag(_ transport: RecordingEventTransport, _ gate: LiveExecutionAuthority,
                              stepSleepMs: UInt64 = 60_000, current: @escaping () -> Bool = { true }) throws -> Task<DesktopResult, Never> {
        let display = WindowDisplay(cocoaBounds: bounds, visible: bounds, primaryTop: 400, id: 101, scale: 1, isPrimary: true)
        func window(_ id: UInt32) -> ManipulationBoundary.Window {
            .init(identity: target(id), title: "Window \(id)", current: current, hit: { _ in .init() },
                  containsLabel: { _ in false }, focus: { false })
        }
        let source = window(51), destination = window(77)
        let boundary = ManipulationBoundary(
            source: source, image: nil, displays: { [display] },
            windowAt: { app, _ in app == "Source" ? source : destination }, windowOn: { _, _ in nil },
            driver: LiveCGEventDriver(transport: transport, stepSleepMs: stepSleepMs, approachTarget: false),
            opener: SafeTargetOpener(), canPost: { true })
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data("""
            {"cmd_id":"a","kind":"cross_drag","args":{"x":40,"y":40,"dx":300,"dy":200,"app":"Source",
            "dest_app":"Destination","display":"display 1","dest_display":"display 1","expect":"New item","modifiers":"alt"}}
            """.utf8))
        return Task {
            await ManipulationDispatch.run(action, boundary: boundary, authority: gate, current: { true },
                                           approval: { _, _, _ in { _ in true } }, forceReview: false, speed: .quick)
        }
    }

    private func waitForDrag(_ transport: RecordingEventTransport) async throws {
        for _ in 0..<400 where !transport.events.contains(where: { name($0) == "left drag" }) {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(transport.events.last.map(name) == "left drag")
    }

    private let released = ["key down 58", "left down", "left drag", "key up 58", "left up"]

    @Test func stopMidDragReleasesBeforeItReturns() async throws {
        let gate = try authority()
        let transport = RecordingEventTransport()
        var lastEvent: ContinuousClock.Instant?
        transport.onPost = { _, _ in lastEvent = .now }
        let running = try dispatchDrag(transport, gate)
        try await waitForDrag(transport)

        gate.revoke()
        let returned = ContinuousClock.now
        // The dispatcher is still asleep. Nothing but Stop can have posted these.
        #expect(transport.events.map(name) == released)
        gate.revoke()
        #expect(transport.events.count == released.count)

        // A new session acts while the old one is still unwinding.
        let next = try authority()
        let nextTransport = RecordingEventTransport()
        let nextRunning = try dispatchDrag(nextTransport, next)
        try await waitForDrag(nextTransport)
        running.cancel()
        let result = await running.value
        #expect(transport.events.map(name) == released)
        #expect(try #require(lastEvent) <= returned)
        #expect(nextTransport.events.map(name) == ["key down 58", "left down", "left drag"])
        next.revoke()
        #expect(nextTransport.events.map(name) == released)
        nextRunning.cancel()
        _ = await nextRunning.value

        let wire = result.wire(id: "a")
        #expect(wire["partial_change"] as? Bool == true)
        #expect(wire["ok"] as? Bool == false && wire["verified"] as? Bool == false)
        #expect(wire["retryable"] as? Bool == false)
        #expect(wire["dispatch_certainty"] as? String == "possibly_sent")
        #expect(result.message.contains("2 input steps") && result.message.contains("let go"), "\(result.message)")
    }

    /// The socket reader and the takeover monitor revoke away from the main actor.
    @Test(arguments: ["revoke", "disconnected", "stopped"])
    func revocationFromAnotherThreadReleasesWithoutWaitingForTheStep(_ path: String) async throws {
        let gate = try authority()
        let transport = RecordingEventTransport()
        let running = try dispatchDrag(transport, gate)
        try await waitForDrag(transport)
        await Task.detached {
            switch path {
            case "revoke": gate.revoke()
            case "disconnected": gate.received(.disconnected)
            default: gate.received(.voiceStopped(message: "Stopped"))
            }
        }.value
        for _ in 0..<400 where transport.events.count < released.count {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(transport.events.map(name) == released)
        running.cancel()
        #expect(await running.value.partialChange)
        #expect(transport.events.map(name) == released)
    }

    @Test func stopMidStrokeReleasesBeforeItReturns() async throws {
        let gate = try authority()
        let transport = RecordingEventTransport()
        let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 60_000, approachTarget: false)
        gate.inputDriver = driver
        let running = Task {
            await canvas(.dragDraw(points: [CGPoint(x: 40, y: 40), CGPoint(x: 300, y: 200), CGPoint(x: 90, y: 300)],
                                   modifiers: ["alt"]), driver, gate)
        }
        try await waitForDrag(transport)
        gate.pauseForCorrection()
        #expect(transport.events.map(name) == released)
        running.cancel()
        let outcome = await running.value
        #expect(transport.events.map(name) == released)
        #expect(outcome.stepsExecuted == 2 && outcome.releasedHeldInputs == 2)
    }

    /// The window goes away while the grant is still live. Unlike an undoable window
    /// placement, an unfinished drag must keep the write fence closed.
    @Test func interruptedDragStaysUnresolvedWhileAuthorityIsActive() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let broker = try ExecutionBroker(directory: folder)
        guard case .accepted(let grant) = try broker.admit(caller: "local", request: "a", body: "a") else {
            Issue.record("No grant"); return
        }
        let gate = try authority()
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
        try broker.consume(grant, command: "a", body: Data([1]))
        let transport = RecordingEventTransport()
        var present = true
        transport.onPost = { event, _ in if case .mouseDraggedModified = event { present = false } }
        let raw = try await dispatchDrag(transport, gate, stepSleepMs: 0, current: { present }).value
        #expect(transport.events.map(name) == released)
        let result = gate.endCommand(raw)
        broker.returned(grant, result: result)
        #expect(result == raw && result.partialChange && !result.retryable)
        #expect(gate.isActive && gate.hasUnresolvedWrite)
        #expect(!gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 60))
        #expect(throws: ExecutionBroker.Failure.self) {
            try broker.consume(grant, command: "b", body: Data([2]))
        }
    }
}
