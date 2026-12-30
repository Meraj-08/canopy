enum LiveVoiceCopy {
    static let start = "Start live voice"
    static let setup = "Set up live voice…"
    static let verified = "Choose \(start) in Pip or Live microphone in the leaf menu. The panel mic dictates a draft."
    static let instructions = "Set up Whisper and allow the microphone below. If Pip is hidden, choose Show Assistant in the leaf menu. Focus the intended window, then expand Pip and choose \(start), or turn on Live microphone in the leaf menu. Say “Canopy” before each request and “Stop” to finish. The panel mic makes a draft for review."
}

/// Separate from the current task's status and draft. A failed attempt to join a task
/// must not hide an approval, an unresolved write warning or a pending transcript.
enum VoiceStartIssue: Equatable {
    case hidden, reviewing, pendingTranscript, busy, preparing, helper, whisper, reviewOnly, microphone, device
    case accessibility, pointer, monitoring, target, planner, connection, confirmation, capture

    var message: String {
        switch self {
        case .hidden: "Choose Show Assistant, then start live voice again. Pip must stay visible."
        case .reviewing: "Finish or stop voice typing before starting live voice."
        case .pendingTranscript: "Use or discard the pending transcript before starting live voice."
        case .busy: "Wait for this task or correction to finish, then start live voice again."
        case .preparing: "Wait for Whisper to finish preparing, then start live voice again."
        case .helper: "Use a build of Canopy with the Whisper tool for live listening. You can still type or use Apple voice typing when available."
        case .reviewOnly: "Apple Speech is for drafts. Use the panel mic to dictate, or choose Whisper in Voice settings for live requests."
        case .whisper: "Live listening needs Whisper. In Voice settings, verify, import or download Whisper Base."
        case .microphone: "In Voice settings, choose Allow next to Microphone. Then start live voice again."
        case .device: "Connect a microphone or choose another input device in Voice settings."
        case .accessibility: "Allow Accessibility in General settings, then focus a window outside Canopy."
        case .pointer: "Choose Guide for written help, or allow pointer and keyboard control in Safety settings for Act."
        case .monitoring: "Choose Guide or allow Input Monitoring in General settings for Act."
        case .target: "Focus the intended window outside Canopy, then start live voice again."
        case .planner: "Check your model and online access in Settings before trying again."
        case .connection: "Couldn’t connect to Canopy’s local helper. Check your model or reopen Canopy and try again."
        case .confirmation: "Canopy couldn’t confirm Whisper. Check Voice settings and try again."
        case .capture: "Couldn’t start the microphone. Check the input device and microphone permission in Voice settings."
        }
    }

    var settings: SettingsScreen.Page? {
        switch self {
        case .helper, .whisper, .reviewOnly, .microphone, .device, .confirmation, .capture: .voice
        case .accessibility, .monitoring: .general
        case .pointer: .safety
        case .planner, .connection: .model
        default: nil
        }
    }
}

extension LiveSessionController {
    func requestVoiceSettings() {
        voiceStartFailure = nil
        if reviewedVoice.activity == .blocked { reviewedVoice.reset() }
        requestedSettingsPage = .voice
    }

    /// A missing planner limits answers, but direct commands can still work.
    var needsVoicePlanner: Bool { !hasPlannerModel || needsOnlineConfirmation || routeRefusal != nil }

    var voiceStartIssue: VoiceStartIssue? {
        if hudVisible == false { return .hidden }
        if reviewedVoice.isActive { return .reviewing }
        if draft.pendingTranscript != nil { return .pendingTranscript }
        if backgroundSchedule.running || correctionPhase != .idle { return .busy }
        if isRunning && (!taskStarted || external || lesson != nil || boundTarget == nil || connection == nil) {
            return .busy
        }
        if voiceChoice.busy { return .preparing }
        if voiceChoice.helper == nil { return .helper }
        // A model can finish verification in the panel itself, without opening Settings.
        if voiceStartFailure == .whisper || voiceStartFailure == .reviewOnly {
            if voiceChoice.liveRoute() != nil { return nil }
            return voiceChoice.selection.provider == .apple ? .reviewOnly : .whisper
        }
        return voiceStartFailure
    }

    func voiceAccessBlocker() -> VoiceStartIssue? {
        guard microphoneAllowed() else { return .microphone }
        if activeMode != .dryRun && !accessibilityAllowed() { return .accessibility }
        if activeMode == .drive {
            guard preferences.effective.driveConsent else { return .pointer }
            guard inputMonitoringAllowed() else { return .monitoring }
        }
        return nil
    }

    func stopVoiceStart(_ issue: VoiceStartIssue) {
        emergencyStop(reason: issue.message)
        voiceStartFailure = issue
    }
}
