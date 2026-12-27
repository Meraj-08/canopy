import Foundation
import Network
import Testing
@testable import CanopyBrainClient

@MainActor
struct BrainConnectionHealthTests {
    @Test(.timeLimit(.minutes(1)))
    func probesRequireAnAdmittedSocketAndCloseWithItsReceiveLoop() async throws {
        let fixture = try LoopbackHealthWebSocket()
        defer { fixture.stop() }
        let client = BrainConnection(url: try await fixture.start())
        #expect(await client.transportHealthPing(onClose: {}) == nil)

        let handshake = Task { try await client.connect() }
        defer { handshake.cancel() }
        let peer = try await fixture.accept()
        defer { peer.cancel() }
        let request = try await fixture.receive(on: peer)
        let envelope = try JSONSerialization.jsonObject(with: request.payload) as? [String: Any]
        #expect(request.opcode == .text && envelope?["type"] as? String == "session.create")
        fixture.send(Data(#"{"type":"session.created","session":"fixture","data":{"session_id":"fixture","local_only":true}}"#.utf8),
                     as: .text, on: peer)
        try await handshake.value

        let (closures, closed) = AsyncStream.makeStream(of: Bool.self)
        let ping = try #require(await client.transportHealthPing { closed.yield(true) })
        var events = await client.eventStream().makeAsyncIterator()
        #expect(await events.next() == .sessionCreated(sessionID: "fixture"))

        let (pongs, pong) = AsyncStream.makeStream(of: Bool.self)
        ping { pong.yield($0) }
        let probe = try await fixture.receive(on: peer)
        #expect(probe.opcode == .ping)
        fixture.send(probe.payload, as: .pong, on: peer)
        var pongIterator = pongs.makeAsyncIterator()
        #expect(await pongIterator.next() == true)

        peer.forceCancel()
        var closedIterator = closures.makeAsyncIterator()
        #expect(await closedIterator.next() == true)
        #expect(await events.next() == .disconnected)
        #expect(await client.transportHealthPing(onClose: {}) == nil)
        await client.stopAndDisconnect(preservingTask: true)
    }
}
