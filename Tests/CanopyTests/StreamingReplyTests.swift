import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct StreamingReplyTests {
    private func withSession(_ body: (LiveSessionController) async throws -> Void) async throws {
        let domain = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(inMemory: true))
        session.setHUDVisible(true)
        defer { session.emergencyStop(reason: "Stopped") }
        try await body(session)
    }

    private func start(_ session: LiveSessionController) async throws -> UUID {
        session.activeMode = .dryRun
        let gate = LiveExecutionAuthority(mode: .dryRun)
        try #require(gate.admit(detector: nil))
        session.authority = gate
        try #require(session.beginTurn(goal: "Explain the document", target: nil, mode: .dryRun))
        var hex = try #require(session.replyTurn?.id)
        try #require(hex.count == 32)
        for offset in [20, 16, 12, 8] {
            hex.insert("-", at: hex.index(hex.startIndex, offsetBy: offset))
        }
        let id = try #require(UUID(uuidString: hex))
        session.isRunning = true
        await session.handleServerEvent(.taskStarted(mode: .dryRun, target: nil))
        return id
    }

    private func partial(_ id: UUID, _ sequence: Int, _ text: String) throws -> BrainServerEvent {
        let json = """
        {"session":"s","type":"assistant.partial","data":{"id":"\(id.uuidString.lowercased())","seq":\(sequence),"text":"\(text)"}}
        """
        return try #require(BrainServerEvent.parse(jsonString: json, expectedSession: "s"))
    }

    @Test func onlyTheTerminalAnswerIsSaved() async throws {
        try await withSession { session in
            let id = try await start(session)
            let initial = session.statusLine
            await session.handleServerEvent(try partial(id, 1, "A draft"))
            #expect(session.streamingReply == "A draft")
            await session.handleServerEvent(try partial(id, 2, "A draft answer"))
            await session.handleServerEvent(try partial(id, 1, "A draft"))
            await session.handleServerEvent(try partial(UUID(), 3, "Different turn"))
            #expect(session.streamingReply == "A draft answer")
            #expect(session.isRunning && session.taskState == .working)
            #expect(session.statusLine == initial && session.companion.state == .thinking)
            let entry = try #require(session.conversations.selectedConversation?.entries.first)
            #expect(entry.reply == nil && entry.steps.isEmpty && entry.status == .running)
            await session.handleServerEvent(.plannerResult(status: "preview", summary: "Final text"))
            await session.handleServerEvent(try partial(id, 3, "A draft answer late"))
            #expect(session.streamingReply == nil && !session.isRunning)
            #expect(session.conversations.selectedConversation?.entries.map(\.reply) == ["Final text"])
        }
    }

    @Test func privateDraftIsNeverAddedToSavedHistory() async throws {
        try await withSession { session in
            session.conversations.setPrivate(true)
            let id = try await start(session)
            await session.handleServerEvent(try partial(id, 1, "Private draft"))
            #expect(session.streamingReply == "Private draft")
            #expect(session.conversations.selectedConversation?.entries.first?.reply == nil)
            await session.handleServerEvent(.plannerResult(status: "preview", summary: "Final answer"))
            #expect(session.streamingReply == nil)
            session.conversations.setPrivate(false)
            #expect(session.conversations.selectedConversation?.entries.isEmpty != false)
        }
    }

    @Test func stopAndReplacementFenceBufferedText() async throws {
        try await withSession { session in
            let old = try await start(session)
            await session.handleServerEvent(try partial(old, 1, "First answer"))
            session.emergencyStop(reason: "Stopped")
            #expect(session.streamingReply == nil)
            #expect(session.conversations.selectedConversation?.entries.first?.reply == "Stopped")
            let next = try await start(session)
            await session.handleServerEvent(try partial(old, 2, "First answer continued"))
            #expect(session.streamingReply == nil)
            await session.handleServerEvent(try partial(next, 1, "Second answer"))
            #expect(session.streamingReply == "Second answer")
        }
    }

    @Test(arguments: ["withdraw", "rewrite", "held", "frame", "redacted", "pause", "error", "revoked", "disconnect"])
    func invalidationIsTerminal(_ reason: String) async throws {
        try await withSession { session in
            let id = try await start(session)
            await session.handleServerEvent(try partial(id, 1, "Safe words"))
            #expect(session.streamingReply == "Safe words")
            switch reason {
            case "withdraw": await session.handleServerEvent(try partial(id, 2, ""))
            case "rewrite": await session.handleServerEvent(try partial(id, 2, "Replaced"))
            case "held": await session.handleServerEvent(.observationHeld(generation: 2, reason: "capture_held"))
            case "frame": await session.handleServerEvent(.visionFrame(seq: 2, accepted: true, reason: nil))
            case "redacted": await session.handleServerEvent(.privacyRedacted(count: 1))
            case "pause": await session.handleServerEvent(.taskPausing)
            case "error": await session.handleServerEvent(.error("failure"))
            case "revoked": session.authority?.revoke()
            default: await session.handleServerEvent(.disconnected)
            }
            await session.handleServerEvent(try partial(id, 3, "Safe words continued"))
            #expect(session.streamingReply == nil)
            #expect(session.conversations.selectedConversation?.entries.first?.reply?.contains("Safe words") != true)
        }
    }
}
