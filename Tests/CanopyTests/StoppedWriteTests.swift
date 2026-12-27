@testable import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct StoppedWriteTests {
    private func fixture(isPrivate: Bool = false) throws -> (LiveSessionController, LiveExecutionAuthority, BrainConnection) {
        let session = LiveSessionController(foreground: { nil })
        session.conversations.setPrivate(isPrivate)
        session.activeMode = .drive
        let gate = LiveExecutionAuthority(mode: .drive)
        try #require(gate.admit { { true } })
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(
            #"{"cmd_id":"stroke","kind":"canvas","args":{}}"#.utf8))
        gate.received(.execute(action))
        let revision = try #require(gate.activeRevision)
        try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 30))
        session.authority = gate
        let socket = BrainConnection(authority: gate)
        session.connection = socket
        session.isRunning = true
        return (session, gate, socket)
    }

    @Test func stopDuringStrokeAllowsCheckingTheWrite() throws {
        let (session, gate, socket) = try fixture()
        try #require(gate.commitWrite())
        session.micEnabled = true
        session.screenCaptureEnabled = true
        session.isLiveStreaming = true
        session.executor = DesktopActionExecutor(ownerToken: "fixture", authority: gate)
        session.takeoverDetector = HumanTakeoverDetector(revoking: gate) { _ in }
        session.emergencyStop()
        #expect(!session.liveEnabled && !session.isLiveStreaming && session.pausedTask == nil)
        #expect(session.executor == nil && session.takeoverDetector == nil && session.authority == nil)
        #expect(!gate.isActive && !gate.commitWrite())
        let token = UUID()
        let notice = HistoryCheck.check(token, "Check the canvas.")
        if session.connection === socket { session.receiveHistoryCheck(notice) }
        #expect(session.historyCheck == notice && session.connection === socket)
        #expect(session.canCheckHistory(token, on: socket))
        #expect(!session.canCheckHistory(UUID(), on: socket))
        #expect(!session.canCheckHistory(token, on: BrainConnection()))
        session.emergencyStop()
    }

    @Test(arguments: ["approval", "settled", "private", "quit", "idle"])
    func stopWithNoEligibleWriteClosesImmediately(_ state: String) throws {
        let (session, gate, _) = try fixture(isPrivate: state == "private")
        switch state {
        case "approval": session.pendingApproval = "Approve?"
        case "settled":
            try #require(gate.commitWrite())
            _ = gate.endCommand(.success("Verified"))
            try #require(!gate.hasUnresolvedWrite)
        case "private", "quit": try #require(gate.commitWrite())
        default: break
        }
        if state == "quit" { session.shutdownOnQuit() } else { session.emergencyStop() }
        #expect(session.connection == nil && session.historyCheck == nil && !gate.isActive)
        #expect(session.pendingApproval == nil)
    }

    @Test(arguments: ["stop", "quit", "private", "new", "expiry"])
    func retirePendingNotice(_ exit: String) throws {
        let (session, gate, socket) = try fixture()
        try #require(gate.commitWrite())
        session.emergencyStop()
        try #require(session.connection === socket)
        let token = UUID()
        session.receiveHistoryCheck(.check(token, "Check the canvas."))
        switch exit {
        case "stop": session.emergencyStop()
        case "quit": session.shutdownOnQuit()
        case "private": session.conversations.setPrivate(true)
        case "new": session.conversations.newConversation()
        default: session.expireHistoryCheck(on: socket)
        }
        #expect(session.connection == nil && session.historyCheck == nil)
        #expect(!session.canCheckHistory(token, on: socket))
        #expect(gate.hasUnresolvedWrite && !gate.commitWrite())
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil),
          arguments: [false, true])
    func stopWhileTypingSettlesOnTheOriginalSocket(failSave: Bool) async throws {
        try await SharingSessionTests().withRecordedBrain(localOnly: true) { url, owner, log in
            let broker = try ExecutionBroker(directory: log.deletingLastPathComponent().appending(path: "Writer"))
            guard case .accepted(let grant) = try broker.admit(caller: "local", request: "first", body: "type") else {
                throw ExecutionBroker.Failure.unavailable
            }
            let session = LiveSessionController(foreground: { nil })
            session.activeMode = .drive
            let gate = LiveExecutionAuthority(mode: .drive)
            try #require(gate.admit { { true } })
            let socket = BrainConnection(url: url, ownerToken: owner, authority: gate)
            try await socket.connect(mode: .drive, driveConsent: true, localOnly: true, historyControls: true)
            session.executionBroker = broker
            session.grant = grant
            session.connection = socket
            session.authority = gate
            session.isRunning = true
            defer { session.emergencyStop() }
            let events = await socket.eventStream(onHistory: { notice in
                if session.connection === socket { session.receiveHistoryCheck(notice) }
            })
            let editor = AXElementSnapshot(ref: 1, role: "AXTextArea", label: "Private field",
                                           frame: [0, 0, 100, 100], focused: true)
            try await socket.sendAXElements([editor], activeApp: "com.apple.TextEdit")
            try await socket.sendTextRequest("type Canopy")
            for await event in events {
                if case .sessionCreated = event { continue }
                guard case .execute(let action) = event, action.kind == "type" else {
                    Issue.record("Expected a typing command, got \(event)")
                    return
                }
                try broker.consume(grant, command: action.id, body: Data([1]))
                break
            }
            let revision = try #require(gate.activeRevision)
            try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 30))
            try #require(gate.commitWrite())
            session.micEnabled = true
            session.isLiveStreaming = true
            session.nativeActionPending = true
            session.emergencyStop(reason: "Stopped")
            try await waitUntil { session.historyCheck != nil }
            guard case .check(let token, let message, _) = session.historyCheck else {
                Issue.record("Missing typing notice")
                return
            }
            #expect(!session.canCheckHistory(token, on: socket))
            #expect(throws: ExecutionBroker.Failure.busy) {
                try broker.admit(caller: "local", request: "next", body: "corrected")
            }
            session.nativeActionPending = false
            #expect(!session.canCheckHistory(token, on: socket))
            broker.returned(grant, verified: false)
            session.receiveHistoryCheck(.result(true, token: token))
            #expect(session.connection === socket && broker.hasBlockingReceipts)
            #expect(throws: ExecutionBroker.Failure.unavailable) {
                try broker.admit(caller: "local", request: "next", body: "corrected")
            }
            #expect(!message.contains("Private field") && !message.contains("Canopy"))
            await #expect(throws: CancellationError.self) { try await socket.sendUndoRequest() }
            await #expect(throws: CancellationError.self) { try await socket.sendTextRequest("yes") }
            await #expect(throws: CancellationError.self) { try await socket.sendAXElements([]) }
            await #expect(throws: CancellationError.self) { try await socket.sendAudioPCM16(Data(), seq: 1) }
            await #expect(throws: CancellationError.self) { try await socket.sendScreenFrame(jpeg: Data(), seq: 1) }
            if failSave {
                let writer = log.deletingLastPathComponent().appending(path: "Writer")
                try FileManager.default.moveItem(at: writer, to: writer.appendingPathExtension("backup"))
            }
            session.checkHistory(UUID(), on: socket)
            #expect(session.canCheckHistory(token, on: socket))
            session.checkHistory(token, on: socket)
            #expect(!session.canCheckHistory(token, on: socket))
            try await waitUntil { session.connection == nil }
            if failSave {
                #expect(session.statusLine.contains("still blocked") && broker.hasBlockingReceipts)
                #expect(throws: ExecutionBroker.Failure.unavailable) {
                    try broker.admit(caller: "local", request: "next", body: "corrected")
                }
                return
            }
            #expect(session.historyCheck == nil && session.statusLine == "Checked. You can make a new request.")
            #expect(!gate.commitWrite())
            _ = try broker.admit(caller: "local", request: "next", body: "corrected")
        }
    }


    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func stopStrokeClickAndDrawOnce() async throws {
        try await SharingSessionTests().withRecordedBrain(localOnly: true, canvas: true) { url, owner, log in
            let broker = try ExecutionBroker(directory: log.deletingLastPathComponent().appending(path: "Writer"))
            let session = LiveSessionController(foreground: { nil })
            session.executionBroker = broker
            session.activeMode = .drive
            defer { session.emergencyStop() }
            let transport = RecordingEventTransport()
            let driver = LiveCGEventDriver(transport: transport, stepSleepMs: 0, approachTarget: false)
            let bounds = CGRect(x: 0, y: 0, width: 600, height: 400)
            let target = InputTargetIdentity(bundleID: "com.figma.Desktop", pid: 100, windowID: 700,
                                             windowBounds: bounds, displayID: 102, captureGeneration: 4)
            var permits = LocalPermitGuard()
            var ids = Set<String>()
            for first in [true, false] {
                guard case .accepted(let grant) = try broker.admit(caller: "local", request: UUID().uuidString,
                                                                  body: "Draw") else {
                    throw ExecutionBroker.Failure.unavailable
                }
                let gate = LiveExecutionAuthority(mode: .drive)
                gate.inputDriver = driver
                try #require(gate.admit { { true } })
                let socket = BrainConnection(url: url, ownerToken: owner, authority: gate)
                try await socket.connect(mode: .drive, driveConsent: true, historyControls: true)
                session.grant = grant
                session.authority = gate
                session.connection = socket
                session.isRunning = true
                let events = await socket.eventStream(onHistory: { notice in
                    if session.connection === socket { session.receiveHistoryCheck(notice) }
                })
                try await socket.sendTextRequest("Draw a short stroke on the canvas")
                var iterator = events.makeAsyncIterator()
                _ = await iterator.next() // session.created
                guard case .execute(let action) = await iterator.next() else {
                    Issue.record("Expected a canvas command")
                    return
                }
                let sid = try #require(await socket.sessionID)
                let permit = try #require(action.permit)
                let revision = try #require(gate.activeRevision)
                try #require(gate.beginCommand(revision: revision, expiresAt: permit.expiresAt))
                let allowed = permits.authorize(action, ownerToken: owner, sessionID: sid, bundleID: target.bundleID,
                                                now: Date().timeIntervalSince1970, authority: gate)
                try #require(allowed)
                ids.insert(permit.permitID)
                try broker.consumeDesktopAction(grant, action: action, sessionID: sid, sourceBundle: target.bundleID)
                let points = try #require(action.args.points).split(separator: ";").map { pair in
                    let xy = pair.split(separator: ",").compactMap { Int($0) }
                    try #require(xy.count == 2)
                    return CGPoint(x: xy[0], y: xy[1])
                }
                let request = CanvasRequest(surface: CanvasSurface(target: target, canvasBounds: bounds),
                                            operation: .dragDraw(points: points))
                session.nativeActionPending = true
                transport.onPost = { event, _ in
                    if first, case .mouseDragged = event { session.emergencyStop() }
                }
                let result = await driver.performCanvas(request, authority: gate, verifyTarget: { target },
                                                        confirm: { _ in true })
                transport.onPost = nil
                let receipt = gate.endCommand(result.ok ? .dispatched("Sent", changed: true) : .failure("Interrupted"))
                broker.returned(grant, result: receipt)
                session.nativeActionPending = false
                if first {
                    #expect(!result.ok && !gate.isActive && gate.hasUnresolvedWrite)
                    #expect(transport.cursorLocation == CGPoint(x: 30, y: 40))
                    #expect(transport.cursorLocation != points.last)
                    try await waitUntil { session.historyCheck != nil }
                    guard case .check(let token, _, _) = session.historyCheck else {
                        Issue.record("Missing stroke notice")
                        return
                    }
                    session.checkHistory(token, on: socket)
                    session.checkHistory(token, on: socket)
                    try await waitUntil { session.connection == nil }
                    #expect(broker.unresolved.map(\.id) == [grant.id])
                    #expect(broker.beginUnresolvedIntentReview() == nil)
                    transport.clear()
                } else {
                    #expect(result.ok && ids.count == 2)
                    #expect(points == [CGPoint(x: 30, y: 40), CGPoint(x: 200, y: 230)])
                    #expect(transport.cursorLocation == points.last)
                    #expect(transport.events.filter { if case .mouseDown = $0 { true } else { false } }.count == 1)
                    try await socket.sendActionResult(id: action.id, result: receipt)
                }
            }
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }
}
