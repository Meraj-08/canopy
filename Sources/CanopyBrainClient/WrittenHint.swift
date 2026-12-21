import Foundation

/// One turn on a dedicated authenticated socket. Nothing here enters BrainServerEvent
/// or the desktop dispatch path, even if a provider returns command-shaped data.
package struct WrittenHint {
    static let provider = "gemini:gemini-3.5-flash-lite"
    let session: String
    private var ready = false
    private var hintID: String?
    private var sequence = 0
    private var finished = false

    init(session: String) { self.session = session }

    enum Output: Equatable {
        case connecting, ready, text(String, final: Bool)
    }

    private struct Envelope: Decodable {
        let session: String
        let type: String
        let data: Payload
    }

    private struct Payload: Decodable {
        let provider: String
        let epoch, generation: Int
        let state, reason, hint_id, text, modality: String?
        let seq: Int?
        let is_partial, turn_complete, executable, playback_allowed: Bool?
        let stats: Stats?
    }

    private struct Stats: Decodable {
        let allow_audio_input, allow_screen_frames, ambient_capture: Bool
        let actions_executed: Int
    }

    mutating func receive(_ line: String) throws -> Output {
        let invalid = BrainProtocolError.invalidEnvelope("Invalid written hint")
        guard !finished, line.utf8.count <= 16_384 else { throw invalid }
        let bytes = Data(line.utf8)
        guard let message = try? JSONDecoder().decode(Envelope.self, from: bytes),
              message.session == session, !session.isEmpty,
              message.data.provider == Self.provider, message.data.epoch == 0,
              let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              let fields = object["data"] as? [String: Any],
              ["target_app", "scope_id", "window_id", "display_id"].allSatisfy({ fields[$0] is NSNull })
        else { throw invalid }
        let data = message.data
        switch message.type {
        case "realtime.state":
            guard !ready, data.generation == 0, let stats = data.stats,
                  !stats.allow_audio_input, !stats.allow_screen_frames, !stats.ambient_capture,
                  stats.actions_executed == 0, data.state == data.reason else { throw invalid }
            if data.state == "connecting" { return .connecting }
            guard data.state == "ready" else { throw invalid }
            ready = true
            return .ready
        case "realtime.hint":
            let keys: Set<String> = ["hint_id", "seq", "epoch", "generation", "text", "is_partial",
                "turn_complete", "provider", "target_app", "scope_id", "window_id", "display_id",
                "modality", "executable", "playback_allowed"]
            guard ready, Set(fields.keys) == keys, data.generation == 1,
                  data.seq == sequence + 1, let id = data.hint_id, !id.isEmpty,
                  hintID == nil || hintID == id, data.modality == "text",
                  data.executable == false, data.playback_allowed == false,
                  let final = data.turn_complete, data.is_partial == !final,
                  let value = data.text, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  value.unicodeScalars.count <= 240,
                  !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw invalid }
            hintID = id
            sequence += 1
            finished = final
            return .text(value, final: final)
        default:
            throw invalid
        }
    }
}

extension WrittenHint {
    package static func validQuestion(_ value: String) -> Bool {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.utf8.count <= 512 else {
            return false
        }
        return value.unicodeScalars.allSatisfy {
            switch $0.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: false
            default: true
            }
        }
    }
}
