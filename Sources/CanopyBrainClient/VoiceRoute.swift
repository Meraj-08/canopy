import Foundation

/// One live.start per connection. Audio frames belong to this recording until disconnect.
public struct VoiceRoute: Equatable, Sendable {
    package static let revision = "5359861c739e955e79d9a303bcbc70fb988958b1"
    package static let allowedModels: Set<String> = ["whisper-base", "whisper-small", "whisper-large-v3-turbo"]
    package let modelID: String
    package let selection: UUID
    package let recording: UUID
    package let language: String

    package init(selection: UUID, recording: UUID = UUID(), language: String, modelID: String = "whisper-base") {
        self.modelID = modelID
        self.selection = selection
        self.recording = recording
        self.language = language
    }

    var wire: [String: Any] {
        ["version": 1, "provider": "whisper", "model_id": modelID,
         "revision": Self.revision, "selection_version": selection.uuidString,
         "recording_id": recording.uuidString, "destination": "local", "language_hint": language]
    }

    init?(wire: Any?) {
        guard let data = wire as? [String: Any],
              let version = data["version"] as? NSNumber, CFGetTypeID(version) != CFBooleanGetTypeID(),
              let model = data["model_id"] as? String, Self.allowedModels.contains(model),
              let saved = data["selection_version"] as? String, let selection = UUID(uuidString: saved),
              let id = data["recording_id"] as? String, let recording = UUID(uuidString: id),
              let language = data["language_hint"] as? String, ["auto", "hi", "en"].contains(language)
        else { return nil }
        self.init(selection: selection, recording: recording, language: language, modelID: model)
        guard NSDictionary(dictionary: self.wire).isEqual(to: data) else { return nil }
    }
}

/// The socket reader closes the gate before forwarding a stop or mismatch to the UI.
enum VoiceGate: Equatable {
    case idle, pending(VoiceRoute), pendingControls(VoiceRoute), listening(VoiceRoute), endingAtBudgetLimit, endingAtTaskStop, closed

    mutating func receive(_ event: BrainServerEvent) -> BrainServerEvent {
        switch event {
        case .voiceReady(let route), .controlsReady(let route), .takeoverReady(let route):
            let expected: VoiceGate = event == .voiceReady(route) ? .pending(route) : .pendingControls(route)
            guard self == expected else {
                self = .closed
                return .voiceUnavailable("Voice confirmation mismatch")
            }
            self = .listening(route)
            return event == .takeoverReady(route) ? event : .voiceReady(route)
        case .spokenTaskStop, .spokenMicOff:
            guard case .listening = self else {
                self = .closed
                return .voiceStopped(message: "Stopped")
            }
            self = .endingAtTaskStop
        case .voiceStopped where self == .endingAtTaskStop:
            // The helper also sends the legacy live.state acknowledgement.
            break
        case .terminalBudget:
            if self != .closed { self = .endingAtBudgetLimit }
        case .voiceStopped, .voiceUnavailable, .disconnected, .liveState:
            self = .closed
        default:
            break
        }
        return event
    }
}
