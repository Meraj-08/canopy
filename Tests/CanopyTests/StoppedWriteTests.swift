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

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func stopWhileTypingSettlesOnTheOriginalSocket() async throws {
        try await SharingSessionTests().withRecordedBrain(localOnly: true) { url, owner, _ in
            let session = LiveSessionController(foreground: { nil })
            session.activeMode = .drive
            let gate = LiveExecutionAuthority(mode: .drive)
            try #require(gate.admit { { true } })
            let socket = BrainConnection(url: url, ownerToken: owner, authority: gate)
            try await socket.connect(mode: .drive, driveConsent: true, localOnly: true, historyControls: true)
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
                break
            }
            let revision = try #require(gate.activeRevision)
            try #require(gate.beginCommand(revision: revision, expiresAt: Date().timeIntervalSince1970 + 30))
            try #require(gate.commitWrite())
            session.emergencyStop(reason: "Stopped")
            try await waitUntil { session.historyCheck != nil }
            guard case .check(let token, let message) = session.historyCheck else {
                Issue.record("Missing typing notice")
                return
            }
            #expect(!message.contains("Private field") && !message.contains("Canopy"))
            await #expect(throws: CancellationError.self) { try await socket.sendUndoRequest() }
            await #expect(throws: CancellationError.self) { try await socket.sendTextRequest("yes") }
            await #expect(throws: CancellationError.self) { try await socket.sendAXElements([]) }
            await #expect(throws: CancellationError.self) { try await socket.sendAudioPCM16(Data(), seq: 1) }
            await #expect(throws: CancellationError.self) { try await socket.sendScreenFrame(jpeg: Data(), seq: 1) }
            session.checkHistory(UUID(), on: socket)
            #expect(session.canCheckHistory(token, on: socket))
            session.checkHistory(token, on: socket)
            #expect(!session.canCheckHistory(token, on: socket))
            try await waitUntil { session.connection == nil }
            #expect(session.historyCheck == nil && session.statusLine == "Checked. You can make a new request.")
            #expect(!gate.commitWrite())
        }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition() && .now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }
}
