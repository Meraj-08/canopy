/// Pip's twelve looks. Each one stands for a state that was really reported,
/// never for the wording of a command, transcript or window.
public enum MascotExpression: String, CaseIterable, Sendable {
    case idle, listening, thinking, working, guiding, watching, waitingApproval, done, unverified, blocked, stopped, noModel

    public enum VoiceActivity: Sendable {
        case idle, preparing, listening, transcribing, readyForReview, blocked, cancelled
    }

    public init(voice: VoiceActivity, isSpeaking: Bool, isRunning: Bool, taskOutcome: String, isInspecting: Bool = false) {
        // A stop request is still pending until the session confirms it.
        if taskOutcome == "Stopping" { self = .thinking }
        else if isRunning { self = isInspecting ? .thinking : .working }
        else if isSpeaking { self = .working }
        else {
            switch voice {
            case .listening: self = .listening
            // Checking the microphone is not listening yet.
            case .preparing, .transcribing: self = .thinking
            case .readyForReview: self = .waitingApproval
            case .blocked: self = .blocked
            case .cancelled: self = .stopped
            case .idle:
                switch taskOutcome {
                case "Verified": self = .done
                case "Unverified", "Uncertain", "Partial", "Incomplete", "Complete", "Guided": self = .unverified
                case "Cancelled", "Stopped": self = .stopped
                case "Blocked", "Failed", "Permission required", "Unavailable", "Guide ended": self = .blocked
                case "Previewed", "Reply": self = .idle
                default: self = .idle
                }
            }
        }
    }

    /// Short words for the state. VoiceOver reads them as Pip's value.
    public var label: String {
        switch self {
        case .idle: "Ready"
        case .listening: "Listening"
        case .thinking: "Thinking"
        case .working: "Working"
        case .guiding: "Guiding"
        case .watching: "Watching"
        case .waitingApproval: "Waiting for you"
        case .done: "Finished"
        case .unverified: "Unverified"
        case .blocked: "Needs attention"
        case .stopped: "Stopped"
        case .noModel: "No model connected"
        }
    }
}
