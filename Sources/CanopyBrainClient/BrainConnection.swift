import CryptoKit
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
    case voiceObservation(requestID: String)
    case execute(DesktopAction)
    case review(EditReview)
    case taskStarted(mode: BrainExecutionMode, target: String?, turn: String? = nil)
    case taskUpdated(status: String, summary: String, turn: String? = nil)
    case taskSettled(turn: String)
    case taskReady(turn: String)
    case recoveryAccepted(id: String, bundle: String)
    case interruptedMutation(command: String)
    case budgetUpdate(BudgetReport)
    case privacyRedacted(count: Int)
    case liveState(String)
    case voiceUnavailable(String)
    case voiceOut(pcm16: Data, seq: UInt32)
    case error(String)
    case disconnected

    /// Parses a JSON text envelope from Canopy Brain into a typed `BrainServerEvent`.
    public static func parse(jsonString: String, expectedSession: String? = nil) -> BrainServerEvent? {
        guard let raw = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
              let type = obj["type"] as? String else {
            return nil
        }
        if let expectedSession, obj["session"] as? String != expectedSession { return nil }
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

        case "ax.query":
            guard data["purpose"] as? String == "voice",
                  let id = data["request_id"] as? String, id.utf8.count == 32,
                  id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { return .error("Invalid voice observation request") }
            return .voiceObservation(requestID: id)

        case "confirm.request":
            guard let bytes = try? JSONSerialization.data(withJSONObject: data),
                  let review = try? JSONDecoder().decode(EditReview.self, from: bytes),
                  review.valid else { return .error("Malformed review request") }
            return .review(review)
        case "action.execute":
            guard let bytes = try? JSONSerialization.data(withJSONObject: data),
                  let action = try? JSONDecoder().decode(DesktopAction.self, from: bytes),
                  !action.id.isEmpty else { return .error("Malformed desktop command") }
            return .execute(action)
        case "undo.result":
            if let id = data["interrupted_cmd_id"] as? String {
                return .interruptedMutation(command: id)
            }
            if data["status"] as? String == "verified" {
                return .statusUpdate("Original window placement restored")
            }
            return .statusUpdate((data["reason"] as? String) ?? "Window undo unavailable")
        case "task.started":
            guard let raw = data["mode"] as? String, let mode = BrainExecutionMode(rawValue: raw)
            else { return .error("Invalid task mode") }
            return .taskStarted(mode: mode, target: data["target_app"] as? String, turn: data["turn_id"] as? String)
        case "task.updated":
            let task = (data["task"] as? [String: Any]) ?? data
            if let id = task["interrupted_cmd_id"] as? String {
                return .interruptedMutation(command: id)
            }
            guard let status = task["status"] as? String else { return nil }
            return .taskUpdated(status: status, summary: (task["summary"] as? String) ?? status,
                                turn: data["turn_id"] as? String)
        case "ax.recovered":
            guard let id = data["recovery_id"] as? String, let bundle = data["active_app"] as? String else { return nil }
            return .recoveryAccepted(id: id, bundle: bundle)
        case "task.ready", "task.settled":
            guard let turn = data["turn_id"] as? String, !turn.isEmpty else { return nil }
            return type == "task.ready" ? .taskReady(turn: turn) : .taskSettled(turn: turn)

        case "budget.update", "budget.report":
            if let budgetData = try? JSONSerialization.data(withJSONObject: data),
               let report = try? JSONDecoder().decode(BudgetReport.self, from: budgetData) {
                return .budgetUpdate(report)
            }
            return nil

        case "privacy.redacted":
            let count = (data["count"] as? Int) ?? 1
            return .privacyRedacted(count: count)

        case "live.state":
            guard let state = data["state"] as? String else { return nil }
            return .liveState(state)
        case "error":
            if data["code"] as? String == "voice_unavailable" {
                return .voiceUnavailable(data["message"] as? String ?? "Voice input unavailable")
            }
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
    // Stop admitting buffered actions even if the controller is still awaiting AX.
    public var executionSessionID: String? { state == .connected ? sessionID : nil }
    private var native = NativeActionSlot()

    public func executeNative(sessionID: String,
                              _ operation: @escaping @MainActor @Sendable () async -> DesktopResult) async -> DesktopResult {
        guard executionSessionID == sessionID, let child = native.begin(operation) else {
            return .failure("Native execution unavailable")
        }
        defer { native.returned() }
        return await withTaskCancellationHandler {
            await child.value
        } onCancel: {
            child.cancel()
        }
    }

    private var receiveLoopTask: Task<Void, Never>?
    private var voiceRefreshUnavailable = false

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
        confirmations: Bool = true,
        reportTaskStarts: Bool = false,
        refreshVoice: Bool = false
    ) async throws {
        guard !native.busy else { throw BrainProtocolError.invalidEnvelope("Native action still draining") }
        native.retire()
        native = NativeActionSlot()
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
            ] + (reportTaskStarts ? ["task.started", "task.settled", "task.ready"] : []) + (refreshVoice ? ["voice.observe"] : [])
        ]
        if let targetApp { payload["target_app"] = targetApp }
        if let ownerToken {
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "") + UUID().uuidString.replacingOccurrences(of: "-", with: "")
            payload["owner_nonce"] = nonce
            payload["owner_proof"] = OwnerProof.sign(token: ownerToken, nonce: nonce)
        }

        try await sendEnvelope(type: "session.create", data: payload)
        do {
            guard case .string(let response) = try await ws.receive(),
                  let object = try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any],
                  let data = object["data"] as? [String: Any],
                  case .sessionCreated(let id) = BrainServerEvent.parse(jsonString: response),
                  !id.isEmpty, id != "unknown"
            else { throw BrainProtocolError.invalidEnvelope("Brain rejected session") }
            if reportTaskStarts, (object["session"] as? String != id || data["mode"] as? String != mode.rawValue ||
                (data["capabilities"] as? [String])?.contains("task.started") != true ||
                (data["capabilities"] as? [String])?.contains("task.settled") != true ||
                (data["capabilities"] as? [String])?.contains("task.ready") != true) {
                throw BrainProtocolError.invalidEnvelope("Restart Canopy Brain to enable task tracking")
            }
            if let ownerToken {
                guard let nonce = payload["owner_nonce"] as? String,
                      let proof = data["server_proof"] as? String,
                      Self.verifyServer(token: ownerToken, nonce: nonce, sessionID: id, proof: proof)
                else { throw BrainProtocolError.invalidEnvelope("Brain authentication failed") }
            }
            voiceRefreshUnavailable = refreshVoice && (data["capabilities"] as? [String])?.contains("voice.observe") != true
            self.sessionID = id
            state = .connected
        } catch {
            ws.cancel(with: .policyViolation, reason: nil)
            state = .disconnected
            throw error
        }
    }

    static func verifyServer(token: String, nonce: String, sessionID: String, proof: String) -> Bool {
        let payload = Data("canopy brain\n\(nonce)\n\(sessionID)".utf8)
        let key = SymmetricKey(data: Data(token.utf8))
        let expected = HMAC<SHA256>.authenticationCode(for: payload, using: key)
        return !token.isEmpty && expected.map { String(format: "%02x", $0) }.joined() == proof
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
            if let id = self.sessionID { continuation.yield(.sessionCreated(sessionID: id)) }
            self.receiveLoopTask = Task {
                while !Task.isCancelled {
                    do {
                        let message = try await ws.receive()
                        switch message {
                        case .string(let text):
                            guard self.task === ws, let sid = self.sessionID else { return }
                            if let event = self.native.receive(text, sessionID: sid) {
                                if case .sessionCreated = event { continue }
                                if case .interruptedMutation = event {
                                    self.state = .stopped
                                    continuation.yield(event)
                                    continuation.finish()
                                    return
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
                        if self.task === ws {
                            self.native.retire()
                            self.state = .disconnected
                        }
                        continuation.yield(.disconnected)
                        continuation.finish()
                        return
                    }
                }
                continuation.finish()
            }
        }
    }

    public func sendTextRequest(_ text: String) async throws {
        try await sendEnvelope(type: "input.text.append", data: ["text": text])
    }

    public func sendAXElements(_ elements: [AXElementSnapshot], activeApp: String? = nil,
                               after actionID: String? = nil, recoveryID: String? = nil) async throws {
        let encoded = try JSONEncoder().encode(elements)
        let jsonArray = try JSONSerialization.jsonObject(with: encoded)
        var data = ["elements": jsonArray]
        if let activeApp { data["active_app"] = activeApp }
        if let actionID { data["cmd_id"] = actionID }
        if let recoveryID { data["recovery_id"] = recoveryID }
        try await sendEnvelope(type: "ax.elements", data: data)
    }

    /// The server waits for the exact advertised frame before starting inference.
    /// No frame sequence means this utterance uses fresh accessibility data alone.
    public func replyToVoiceQuery(_ id: String, observation: DesktopObservation?,
                                  frame: (seq: UInt32, jpeg: Data)? = nil) async throws {
        var data: [String: Any] = ["request_id": id]
        if let observation {
            data["active_app"] = observation.bundleID
            data["elements"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(observation.elements))
            if let frame { data["frame_seq"] = frame.seq }
        }
        try await sendEnvelope(type: "ax.result", data: data)
        if observation != nil, let frame, !Task.isCancelled {
            try await sendScreenFrame(jpeg: frame.jpeg, seq: frame.seq)
        }
    }

    public func sendScreenFrame(jpeg: Data, seq: UInt32, timestamp: Double = Date().timeIntervalSince1970) async throws {
        guard let task else { throw BrainProtocolError.invalidEnvelope("Not connected") }
        try native.requireDelivery()
        let frame = BinaryMediaFrame(kind: .screenFrame, timestamp: timestamp, seq: seq, payload: jpeg)
        try await deliver { try await task.send(.data(frame.encode())) }
    }

    public func sendAudioPCM16(_ pcm: Data, seq: UInt32, timestamp: Double = Date().timeIntervalSince1970) async throws {
        guard let task else { throw BrainProtocolError.invalidEnvelope("Not connected") }
        try native.requireDelivery()
        let frame = BinaryMediaFrame(kind: .audioIn, timestamp: timestamp, seq: seq, payload: pcm)
        try await deliver { try await task.send(.data(frame.encode())) }
    }

    public func replyToReview(_ review: EditReview, approval: DesktopObservation?) async throws {
        var reply: [String: Any] = ["review_id": review.reviewID, "approved": false]
        if let approval, approval.bundleID == review.targetApp {
            reply["approved"] = true
            reply["target_app"] = approval.bundleID
            let bytes = try JSONEncoder().encode(approval.elements)
            reply["elements"] = try JSONSerialization.jsonObject(with: bytes)
        }
        try await sendEnvelope(type: "confirm.reply", data: reply)
    }

    public func sendActionResult(id: String, result: DesktopResult) async throws {
        try await sendEnvelope(type: "action.result", data: result.wire(id: id))
    }

    public func setLive(_ enabled: Bool, languageHint: String = "auto") async throws {
        guard !enabled || !voiceRefreshUnavailable else {
            throw BrainProtocolError.invalidEnvelope("Restart Canopy Brain to refresh the target before speech commands")
        }
        try await sendEnvelope(type: enabled ? "live.start" : "live.stop",
                               data: enabled ? ["language_hint": languageHint] : [:])
    }

    public func sendUndoRequest() async throws {
        try await sendEnvelope(type: "undo.request", data: [:])
    }

    public func stopAndDisconnect() async {
        native.retire()
        receiveLoopTask?.cancel()
        receiveLoopTask = nil
        // Detach before suspending. A repeated stop cannot send another
        // dismissal, and a late completion cannot tear down a new socket.
        state = .stopped
        guard let closing = task else { return }
        task = nil
        try? await closing.send(.string(envelope(type: "task.dismiss", data: [:])))
        closing.cancel(with: .normalClosure, reason: nil)
    }

    private func sendEnvelope(type: String, data: [String: Any]) async throws {
        guard let task else { throw BrainProtocolError.invalidEnvelope("Not connected") }
        let text = try envelope(type: type, data: data)
        try await deliver { try await task.send(.string(text)) }
    }

    private func envelope(type: String, data: [String: Any]) throws -> String {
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
        return text
    }

    // Cancellation cannot recall a packet already handed to the transport.
    // Retire its child and reject a late success even if send ignores cancellation.
    func deliver(_ send: @escaping @Sendable () async throws -> Void) async throws {
        try native.requireDelivery()
        let socket = task
        let id = UUID()
        let child = Task {
            try Task.checkCancellation()
            try await send()
            try Task.checkCancellation()
        }
        native.track(id, child)
        defer { native.removeDelivery(id) }
        try await withTaskCancellationHandler {
            try await child.value
        } onCancel: {
            child.cancel()
        }
        guard task === socket else { throw CancellationError() }
        try native.requireDelivery()
    }
}
