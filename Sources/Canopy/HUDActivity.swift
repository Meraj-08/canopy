import CanopyOverlay
import CanopySpeech

/// The face and written disclosure share a state. Never interpret display text as a receipt.
enum HUDActivity: CaseIterable {
    case idle, preparing, listening, microphone, transcribing, reviewing
    case thinking, working, waiting, guiding, stopped, blocked, unverified, finished, reply
    case requesting, sharing

    static func resolve(companion: CompanionModel, running: Bool = false,
                        voice: VoiceControlActivity = .idle, hasSound: Bool = false,
                        reviewing: Bool = false, liveMic: Bool = false, sharing: Bool = false,
                        requesting: Bool = false, reduceMotion: Bool = false) -> Self {
        if !running && !liveMic && !sharing && !requesting {
            switch voice {
            case .preparing: return .preparing
            case .listening: return hasSound && !reduceMotion ? .microphone : .listening
            case .transcribing: return .transcribing
            case .blocked: return .blocked
            case .cancelled: return .stopped
            case .idle, .readyForReview: if reviewing { return .reviewing }
            }
        }
        if companion.state == .confirming { return .waiting }
        if companion.state == .guiding { return .guiding }
        if companion.expression == .reply { return .reply }
        if running { return companion.state == .thinking ? .thinking : .working }
        if requesting { return .requesting }
        switch companion.outcome {
        case .blocked: return .blocked
        case .unverified: return .unverified
        case .stopped: return .stopped
        case .finished: return .finished
        case nil: break
        }
        if liveMic { return companion.expression == .micActivity && !reduceMotion ? .microphone : .listening }
        if sharing { return .sharing }
        return companion.state == .stopped ? .stopped : .idle
    }

    var hidesSessionDetails: Bool {
        switch self {
        case .listening, .microphone, .preparing, .transcribing, .reviewing: true
        default: false
        }
    }

    func hidesConversationBubble(isStreaming: Bool, voice: VoiceControlActivity,
                                 localVoiceAvailable: Bool) -> Bool {
        !isStreaming && (hidesSessionDetails || voice.hidesHUDSessionDetails(localVoiceAvailable: localVoiceAvailable))
    }

    var expression: PipExpression {
        switch self {
        case .listening: .listening
        case .microphone: .micActivity
        case .thinking, .working, .transcribing: .working
        case .reply: .reply
        default: .neutral
        }
    }

    var label: (title: String, icon: String) {
        switch self {
        case .idle: ("Ready", "leaf")
        case .preparing: ("Checking microphone", "mic")
        case .listening: ("Listening", "waveform")
        case .microphone: ("Listening", "waveform")
        case .transcribing: ("Transcribing", "waveform")
        case .reviewing: ("Review transcript", "text.bubble")
        case .thinking: ("Thinking", "ellipsis")
        case .working: ("Working", "gearshape")
        case .waiting: ("Waiting for review", "hourglass")
        case .guiding: ("Guiding", "hand.point.up.left.fill")
        case .stopped: ("Stopped", "stop.circle.fill")
        case .blocked: ("Blocked", "exclamationmark.triangle.fill")
        case .unverified: ("Unverified", "questionmark.circle.fill")
        case .finished: ("Finished", "checkmark.circle.fill")
        case .reply: ("Written reply", "text.bubble.fill")
        case .requesting: ("Live capture requested", "circle.dotted")
        case .sharing: ("Sharing screen", "rectangle.inset.filled")
        }
    }
}

extension VoiceControlActivity {
    func hidesHUDSessionDetails(localVoiceAvailable: Bool) -> Bool {
        localVoiceAvailable && (self == .blocked || self == .cancelled)
    }
}

extension LiveSessionController {
    var hudLiveMic: Bool { micEnabled && isLiveStreaming }
    var hudLocalVoiceAvailable: Bool { !isRunning && !liveEnabled }

    func hudActivity(reduceMotion: Bool = false) -> HUDActivity {
        HUDActivity.resolve(companion: companion, running: isRunning,
                            voice: reviewedVoice.activity, hasSound: reviewedVoice.hasSound,
                            reviewing: draft.pendingTranscript != nil || draft.reviewingVoice,
                            liveMic: hudLiveMic, sharing: screenCaptureEnabled,
                            requesting: micEnabled && !hudLiveMic, reduceMotion: reduceMotion)
    }
}
