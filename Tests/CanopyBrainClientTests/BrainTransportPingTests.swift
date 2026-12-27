import Foundation
import Network
import Testing
@testable import CanopyBrainClient

@MainActor
struct BrainTransportPingTests {
    @Test(.timeLimit(.minutes(1)))
    func loopbackPingsUseOnlyControlFramesAndFailOnSocketDrop() async throws {
        let fixture = try LoopbackHealthWebSocket()
        defer { fixture.stop() }
        let url = try await fixture.start()
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let socket = session.webSocketTask(with: url)
        socket.resume()

        // The fixture accepts text but performs no action on it.
        let command = "fixture-command"
        let send = Task { try await socket.send(.string(command)) }
        defer { send.cancel() }
        let peer = try await fixture.accept()
        defer { peer.cancel() }
        try await send.value
        let initial = try await fixture.receive(on: peer)
        #expect(initial.opcode == .text && initial.payload == Data(command.utf8))

        // The app keeps a receive outstanding while its session is live.
        let receive = Task { try await socket.receive() }
        defer { receive.cancel() }

        let (replies, reply) = AsyncStream.makeStream(of: Bool.self)
        var repliesIterator = replies.makeAsyncIterator()
        let ping = socket.healthPing
        ping { reply.yield($0) }
        let firstPing = try await fixture.receive(on: peer)
        #expect(firstPing.opcode == .ping)
        fixture.send(firstPing.payload, as: .pong, on: peer)
        #expect(await repliesIterator.next() == true)

        ping { reply.yield($0) }
        let secondPing = try await fixture.receive(on: peer)
        #expect(secondPing.opcode == .ping)
        peer.forceCancel()
        await #expect(throws: (any Error).self) { _ = try await receive.value }
        socket.cancel(with: .goingAway, reason: nil)
        #expect(await repliesIterator.next() == false)
    }
}

/// Binds only to loopback and exposes WebSocket control frames to the test.
@MainActor
final class LoopbackHealthWebSocket {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "CanopyTests.WebSocketControlFrames")
    private let connections: AsyncStream<NWConnection>

    init() throws {
        let options = NWProtocolWebSocket.Options()
        options.autoReplyPing = false
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(options, at: 0)
        listener = try NWListener(using: parameters)
        let (connections, accepted) = AsyncStream.makeStream(of: NWConnection.self, bufferingPolicy: .bufferingNewest(1))
        self.connections = connections
        listener.newConnectionHandler = { [queue] in
            $0.start(queue: queue)
            accepted.yield($0)
        }
    }

    func start() async throws -> URL {
        let (states, updates) = AsyncStream.makeStream(of: NWListener.State.self)
        listener.stateUpdateHandler = { updates.yield($0) }
        listener.start(queue: queue)
        for await state in states {
            if case .failed(let error) = state { throw error }
            if case .ready = state { break }
        }
        let port = try #require(listener.port)
        return try #require(URL(string: "ws://127.0.0.1:\(port.rawValue)/"))
    }

    func stop() { listener.cancel() }

    func accept() async throws -> NWConnection {
        var iterator = connections.makeAsyncIterator()
        return try #require(await iterator.next())
    }

    struct Frame: Sendable {
        let opcode: NWProtocolWebSocket.Opcode
        let payload: Data
    }

    func receive(on peer: NWConnection) async throws -> Frame {
        let (frames, received) = AsyncThrowingStream<Frame, any Error>.makeStream()
        peer.receiveMessage { content, context, _, error in
            if let error {
                received.finish(throwing: error)
                return
            }
            if let metadata = context?.protocolMetadata(definition: NWProtocolWebSocket.definition)
                    as? NWProtocolWebSocket.Metadata {
                received.yield(Frame(opcode: metadata.opcode, payload: content ?? Data()))
            }
            received.finish()
        }
        var iterator = frames.makeAsyncIterator()
        return try #require(await iterator.next())
    }

    func send(_ payload: Data, as opcode: NWProtocolWebSocket.Opcode, on peer: NWConnection) {
        let metadata = NWProtocolWebSocket.Metadata(opcode: opcode)
        peer.send(content: payload, contentContext: .init(identifier: "fixture", metadata: [metadata]),
                  isComplete: true, completion: .contentProcessed { _ in })
    }
}
