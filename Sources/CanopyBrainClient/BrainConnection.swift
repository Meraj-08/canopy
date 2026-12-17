import Foundation

public enum BrainConnectionState: String, Sendable, Equatable {
    case disconnected
    case connecting
    case connected
    case stopped
}

/// Decoded server-to-client events arriving over the Canopy Protocol v2 WebSocket.
public enum BrainServerEvent: Sendable, Equatable {
    case sessionCreated(sessionID: String)
    case statusUpdate(String)
    case drawAnnotation(id: String, kind: String, x: Double, y: Double, width: Double, height: Double, label: String?)
    case clearOverlay
    case actionCommand(id: String, kind: String, target: String?, text: String?, x: Double?, y: Double?, permit: DispatchPermitToken?)
    case budgetUpdate(BudgetReport)
    case privacyRedacted(count: Int)
    case voiceOut(pcm16: Data, seq: UInt32)
    case error(String)
    case disconnected

    /// Parses a JSON text envelope from Canopy Brain into a typed `BrainServerEvent`.
    public static func parse(jsonString: String) -> BrainServerEvent? {
        guard let raw = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }
        let data = obj["data"] as? [String: Any] ?? [:]

        switch type {
        case "session.created":
            let sid = (data["session_id"] as? String) ?? (obj["session"] as? String) ?? "unknown"
            return .sessionCreated(sessionID: sid)

        case "status", "task.status", "assistant.text":
            let msg = (data["text"] as? String) ?? (data["message"] as? String) ?? ""
            return .statusUpdate(msg)

        case "overlay.draw", "draw":
            let id = (data["id"] as? String) ?? UUID().uuidString
            let kind = (data["kind"] as? String) ?? (data["shape"] as? String) ?? "circle"
            let x = (data["x"] as? Double) ?? 0.5
            let y = (data["y"] as? Double) ?? 0.5
            let w = (data["width"] as? Double) ?? (data["w"] as? Double) ?? 0.08
            let h = (data["height"] as? Double) ?? (data["h"] as? Double) ?? 0.08
            let label = data["label"] as? String
            return .drawAnnotation(id: id, kind: kind, x: x, y: y, width: w, height: h, label: label)

        case "overlay.clear", "draw.clear":
            return .clearOverlay

        case "action.execute", "command":
            let id = (data["cmd_id"] as? String) ?? (obj["id"] as? String) ?? UUID().uuidString
            let kind = (data["kind"] as? String) ?? (data["action"] as? String) ?? "noop"
            let target = data["target"] as? String
            let text = data["text"] as? String
            let x = data["x"] as? Double
            let y = data["y"] as? Double
            var permit: DispatchPermitToken?
            if let permitObj = data["permit"],
               let permitData = try? JSONSerialization.data(withJSONObject: permitObj) {
                permit = try? JSONDecoder().decode(DispatchPermitToken.self, from: permitData)
            }
            return .actionCommand(id: id, kind: kind, target: target, text: text, x: x, y: y, permit: permit)

        case "budget.update":
            if let budgetData = try? JSONSerialization.data(withJSONObject: data),
               let report = try? JSONDecoder().decode(BudgetReport.self, from: budgetData) {
                return .budgetUpdate(report)
            }
            return nil

        case "privacy.redacted":
            let count = (data["count"] as? Int) ?? 1
            return .privacyRedacted(count: count)

        case "error":
            let msg = (data["message"] as? String) ?? "Unknown brain error"
            return .error(msg)

        default:
            return nil
        }
    }
}

/// Native Swift 6 WebSocket client connecting Canopy.app to local or wss:// Canopy Brain.
public actor BrainConnection {
    public let url: URL
    private let ownerToken: String?
    private var task: URLSessionWebSocketTask?
    private let session: URLSession
    public private(set) var state: BrainConnectionState = .disconnected
    public private(set) var sessionID: String?
    private var receiveLoopTask: Task<Void, Never>?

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

    /// Streams decoded text & binary server events until the WebSocket disconnects.
    public func eventStream() -> AsyncStream<BrainServerEvent> {
        AsyncStream { continuation in
            self.receiveLoopTask?.cancel()
            guard let ws = self.task else {
                continuation.yield(.disconnected)
                continuation.finish()
                return
            }
            self.receiveLoopTask = Task {
                while !Task.isCancelled {
                    do {
                        let message = try await ws.receive()
                        switch message {
                        case .string(let text):
                            if let event = BrainServerEvent.parse(jsonString: text) {
                                if case .sessionCreated(let sid) = event {
                                    self.setSessionID(sid)
                                }
                                continuation.yield(event)
                            }
                        case .data(let raw):
                            if let frame = try? BinaryMediaFrame.decode(raw), frame.kind == .voiceOut {
                                continuation.yield(.voiceOut(pcm16: frame.payload, seq: frame.seq))
                            }
                        @unknown default:
                            break
                        }
                    } catch {
                        continuation.yield(.disconnected)
                        continuation.finish()
                        return
                    }
                }
                continuation.finish()
            }
        }
    }

    private func setSessionID(_ sid: String) {
        self.sessionID = sid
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

    public func sendAudioPCM16(_ pcm: Data, seq: UInt32, timestamp: Double = Date().timeIntervalSince1970) async throws {
        guard let task else { throw BrainProtocolError.invalidEnvelope("Not connected") }
        let frame = BinaryMediaFrame(kind: .audioIn, timestamp: timestamp, seq: seq, payload: pcm)
        try await task.send(.data(frame.encode()))
    }

    public func sendActionResult(id: String, ok: Bool, message: String) async throws {
        try await sendEnvelope(type: "action.result", data: [
            "cmd_id": id,
            "ok": ok,
            "message": message
        ])
    }

    public func sendUndoRequest() async throws {
        try await sendEnvelope(type: "undo.request", data: [:])
    }

    public func stopAndDisconnect() async {
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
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
