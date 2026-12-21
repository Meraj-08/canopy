import Foundation

/// One live.start per connection. Audio frames belong to this recording until disconnect.
public struct VoiceRoute: Equatable, Sendable {
    package static let revision = "5359861c739e955e79d9a303bcbc70fb988958b1"
    package let selection: UUID
    package let recording: UUID
    package let language: String

    package init(selection: UUID, recording: UUID = UUID(), language: String) {
        self.selection = selection
        self.recording = recording
        self.language = language
    }

    var wire: [String: Any] {
        ["version": 1, "provider": "whisper", "model_id": "whisper-base",
         "revision": Self.revision, "selection_version": selection.uuidString,
         "recording_id": recording.uuidString, "destination": "local", "language_hint": language]
    }

    init?(wire: Any?) {
        guard let data = wire as? [String: Any],
              let version = data["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              let saved = data["selection_version"] as? String, let selection = UUID(uuidString: saved),
              let id = data["recording_id"] as? String, let recording = UUID(uuidString: id),
              let language = data["language_hint"] as? String, ["auto", "hi", "en"].contains(language)
        else { return nil }
        self.init(selection: selection, recording: recording, language: language)
        guard NSDictionary(dictionary: self.wire).isEqual(to: data) else { return nil }
    }
}

/// The socket reader closes the gate before forwarding a stop or mismatch to the UI.
enum VoiceGate: Equatable {
    case idle, pending(VoiceRoute), listening(VoiceRoute), closed

    mutating func receive(_ event: BrainServerEvent) -> BrainServerEvent {
        switch event {
        case .voiceReady(let route):
            guard self == .pending(route) else {
                self = .closed
                return .voiceUnavailable("Voice confirmation mismatch")
            }
            self = .listening(route)
        case .voiceStopped, .voiceUnavailable, .disconnected, .liveState:
            self = .closed
        default:
            break
        }
        return event
    }
}
