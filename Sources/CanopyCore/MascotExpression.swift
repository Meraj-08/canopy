/// A presentation state only. It derives from reported activity, never from
/// the wording of a command, transcript or application content.
public enum MascotExpression: String, CaseIterable, Sendable {
    case idle, preparing, listening, transcribing, focused, working, speaking, done, blocked, stopping, cancelled

    public enum VoiceActivity: Sendable {
        case idle, preparing, listening, transcribing, readyForReview, blocked, cancelled
    }

    public init(voice: VoiceActivity, isSpeaking: Bool, isRunning: Bool, taskOutcome: String, isInspecting: Bool = false) {
        switch voice {
        case .listening: self = .listening
        case .transcribing: self = .transcribing
        case .preparing: self = .preparing
        default:
            if taskOutcome == "Stopping" { self = .stopping }
            else if isSpeaking { self = .speaking }
            else if isRunning { self = isInspecting ? .focused : .working }
            else {
                switch voice {
                case .readyForReview: self = .idle
                case .blocked: self = .blocked
                case .cancelled: self = .cancelled
                case .idle:
                    switch taskOutcome {
                    case "Complete", "Verified", "Guided", "Previewed": self = .done
                    case "Cancelled", "Stopped": self = .cancelled
                    case "Blocked", "Incomplete", "Permission required", "Unavailable", "Guide ended": self = .blocked
                    default: self = .idle
                    }
                default: self = .idle
                }
            }
        }
    }

    public var label: String {
        switch self {
        case .idle: "Ready"
        case .preparing: "Checking microphone"
        case .listening: "Listening"
        case .transcribing: "Transcribing"
        case .focused: "Inspecting"
        case .working: "Working"
        case .speaking: "Speaking"
        case .done: "Done"
        case .blocked: "Needs attention"
        case .stopping: "Stopping"
        case .cancelled: "Stopped"
        }
    }
}
