import Foundation

public enum BrainConnectionState: String, Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case stopped
}

/// Native Swift 6 WebSocket client connecting Canopy.app to local or wss:// Canopy Brain.
public actor BrainConnection {
    public let url: URL
    private let ownerToken: String?
    private var task: URLSessionWebSocketTask?
    private let session: URLSession
    public private(set) var state: BrainConnectionState = .disconnected
    public private(set) var sessionID: String?

    public init(url: URL = URL(string: "ws://127.0.0.1:8765/v1/session")!, ownerToken: String? = nil) {
        self.url = url
        self.ownerToken = ownerToken
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        self.session = URLSession(configuration: config)
    }

    public func connect(
        mode: BrainExecutionMode = .dryRun,
        targetApp: String? = nil,
        driveConsent: Bool = false,
        confirmations: Bool = true
    ) async throws {
        state = .connecting
        let ws = session.webSocketTask(with: url)
        self.task = ws
        ws.resume()

        var payload: [String: Any] = [
            "client": "Canopy.app/2.0",
            "mode": mode.rawValue,
            "modes": BrainExecutionMode.allCases.map(\.rawValue),
            "drive_consent": driveConsent,
            "confirmations": confirmations,
            "platform": "macos",
            "capabilities": [
                "ax.query", "ax.elements", "ax.verify", "live",
                "draw", "routines", "permits.hmac", "undo.window",
                "privacy.shield", "budget.guard"
            ]
        ]
        if let targetApp { payload["target_app"] = targetApp }
        if let ownerToken {
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            payload["owner_nonce"] = nonce
            payload["owner_proof"] = OwnerProof.sign(token: ownerToken, nonce: nonce)
        }

        try await sendEnvelope(type: "session.create", data: payload)
        state = .connected
    }

    public func sendTextRequest(_ text: String) async throws {
        try await sendEnvelope(type: "input.text.append", data: ["text": text])
    }

    public func sendAXElements(_ elements: [AXElementSnapshot]) async throws {
        let encoded = try JSONEncoder().encode(elements)
        let jsonArray = try JSONSerialization.jsonObject(with: encoded)
        try await sendEnvelope(type: "ax.elements", data: ["elements": jsonArray])
    }

    public func sendScreenFrame(jpeg: Data, seq: UInt32, timestamp: Double = Date().timeIntervalSince1970) async throws {
        guard let task else { throw BrainProtocolError.invalidEnvelope("Not connected") }
        let frame = BinaryMediaFrame(kind: .screenFrame, timestamp: timestamp, seq: seq, payload: jpeg)
        try await task.send(.data(frame.encode()))
    }

    public func sendUndoRequest() async throws {
        try await sendEnvelope(type: "undo.request", data: [:])
    }

    public func stopAndDisconnect() async {
        try? await sendEnvelope(type: "task.dismiss", data: [:])
        task?.cancel(with: .normalClosure, reason: nil)
        task = nil
        state = .stopped
    }

    private func sendEnvelope(type: String, data: [String: Any]) async throws {
        guard let task else { throw BrainProtocolError.invalidEnvelope("Not connected") }
        let env: [String: Any] = [
            "type": type,
            "id": UUID().uuidString.prefix(16).lowercased(),
            "session": sessionID as Any,
            "ts": Date().timeIntervalSince1970,
            "data": data
        ]
        let bytes = try JSONSerialization.data(withJSONObject: env)
        guard let text = String(data: bytes, encoding: .utf8) else {
            throw BrainProtocolError.invalidEnvelope("UTF-8 encoding failed")
        }
        try await task.send(.string(text))
    }
}
