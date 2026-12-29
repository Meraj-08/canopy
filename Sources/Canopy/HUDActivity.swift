import CanopyBrainClient
import CanopyCore
import CanopyOverlay
import CanopySpeech

/// Shared presentation mapping used by both the floating HUD (`HUDActivity`) and
/// the command panel (`PanelState.look(in:)`). Actual structured events drive state;
/// display prose and privacy facts never alter Pip's activity or look.
enum PipPresentation {
    static func activity(for blocker: Blocker) -> HUDActivity {
        switch blocker {
        case .noModel: .noModel
        case .slow: .thinking
        case .busy: .working
        case .noWindow, .needsNamesAndText, .needsPointer: .waiting
        case .modelRetired, .signedOut, .planUsedUp, .badKey, .chargesUnclear,
             .offline, .localServerOff, .spendingLimit, .priceUnknown,
             .noAccessibility, .permissionLost, .noScreenRecording, .noInputMonitoring,
             .unreadableWindow, .windowTooBig, .passwordOnScreen,
             .secretOnScreen, .secretInRequest, .humanCheck, .helperRestarted:
            .blocked
        }
    }

    static func runningActivity(taskState: TaskState?, blocker: Blocker?,
                                companionState: CompanionState, mode: PipMode) -> HUDActivity {
        if let blocker {
            switch blocker {
            case .slow: return .thinking
            case .busy: return .working
            default: break
            }
        }
        if companionState == .guiding { return .guiding }
        if taskState == .looking { return .thinking }
        if taskState == .working {
            switch mode {
            case .act: return companionState == .thinking ? .thinking : .working
            case .guide: return companionState == .thinking ? .thinking : .guiding
            case .watch: return .watching
            }
        }
        if companionState == .thinking { return .thinking }
        switch mode {
        case .act: return .working
        case .guide: return .guiding
        case .watch: return .watching
        }
    }

    static func activity(for end: TaskEnd, showsReplyPill: Bool = false) -> HUDActivity {
        switch end {
        case .reply: showsReplyPill ? .reply : .idle
        case .checked: .finished
        case .sentNotChecked, .partly, .mayHaveChanged: .unverified
        case .question, .paused: .waiting
        case .stopped, .takenOver: .stopped
        case .notPossible, .needsWholeRequest: .blocked
        }
    }

    static func panelLook(state: PanelState, mode: PipMode) -> MascotExpression {
        if state.stopPending, state.task.isRunning { return .thinking }
        if state.task.state == .asking { return .waitingApproval }
        if state.task.isRunning {
            return runningActivity(taskState: state.task.state, blocker: state.task.blocker,
                                   companionState: .idle, mode: mode).look
        }
        if state.isListening { return .listening }
        if state.liveVoiceAsked, state.task.blocker == nil { return .blocked }
        if let blocker = state.task.blocker { return activity(for: blocker).look }
        if state.ambiguousApp != nil { return .waitingApproval }
        switch state.task.state {
        case .idle: return state.model == nil ? .noModel : .idle
        case .looking, .working, .asking:
            return runningActivity(taskState: state.task.state, blocker: nil,
                                   companionState: .idle, mode: mode).look
        case .ended(let end):
            return activity(for: end).look
        }
    }
}

/// The face and written disclosure share a state. Never interpret display text as a receipt.
enum HUDActivity: CaseIterable {
    case idle, preparing, listening, microphone, transcribing, reviewing
    case thinking, working, waiting, guiding, watching, stopped, blocked, unverified, finished, reply
    case requesting, sharing, noModel

    static func resolve(companion: CompanionModel, running: Bool = false,
                        voice: VoiceControlActivity = .idle, hasSound: Bool = false,
                        reviewing: Bool = false, liveMic: Bool = false, sharing: Bool = false,
                        requesting: Bool = false, reduceMotion: Bool = false,
                        task: TaskView? = nil, mode: PipMode = .act,
                        pendingReview: Bool = false, stopPending: Bool = false,
                        watch: WatchPhase? = nil, retired: Bool = false) -> Self {
        let isRunning = running || task?.isRunning == true

        // 1. Pending stop or pause drain: never show Stopped until confirmed.
        if stopPending && (isRunning || companion.state == .confirming) {
            return .thinking
        }

        // 2. Active review / one-use consent gate beats live tasks, mic and stale status updates.
        let companionConfirming = companion.state == .confirming && task?.state != .working && task?.state != .looking
        if pendingReview || task?.state == .asking || companionConfirming {
            return .waiting
        }

        // 3. Local click/hold-to-talk capture and review while idle.
        if !isRunning && !liveMic && !sharing && !requesting {
            switch voice {
            case .preparing: return .preparing
            case .listening: return hasSound && !reduceMotion ? .microphone : .listening
            case .transcribing: return .transcribing
            case .blocked: return .blocked
            case .cancelled: return .stopped
            case .idle, .readyForReview: if reviewing { return .reviewing }
            }
        }

        // 4. Live task beats stale replies and continuous mic listening.
        if isRunning {
            return PipPresentation.runningActivity(
                taskState: task?.state,
                blocker: task?.blocker,
                companionState: companion.state,
                mode: mode
            )
        }

        // 5. Active local Watch (checking or watching a window).
        if case .checking = watch { return .watching }
        if case .watching = watch { return .watching }

        // 6. Awaiting capture confirmation beats stale replies, outcomes and passive sharing.
        if requesting { return .requesting }

        // 7. Paused task waits for explicit Resume or End (beats stale guiding state on paused lessons).
        if !retired, case .ended(.paused) = task?.state { return .waiting }

        // 8. Active retained Guide cue on screen.
        if companion.state == .guiding { return .guiding }

        // 9. Pinned written voice feedback stays visible over ongoing mic samples and prior outcomes.
        let pinnedVoiceFeedback = companion.expression == .reply && companion.conversationReply == nil
        if pinnedVoiceFeedback { return .reply }

        // 10. Active live speech detected clears prior idle outcomes/replies.
        if liveMic && companion.expression == .micActivity {
            return reduceMotion ? .listening : .microphone
        }

        // 11. Active task blocker when idle (unless retired by hiding Pip).
        if !retired, let blocker = task?.blocker {
            return PipPresentation.activity(for: blocker)
        }

        // 12. Structured task outcome when present and not retired.
        if !retired, case .ended(let end) = task?.state {
            switch end {
            case .mayHaveChanged:
                // Never mask an unresolved/uncertain desktop change as clean Stopped or Done.
                return .unverified
            case .sentNotChecked, .partly:
                return companion.state == .stopped ? .stopped : .unverified
            case .checked:
                if companion.state == .stopped { return .stopped }
                if liveMic && companion.outcome == nil && companion.expression != .reply {
                    return .listening
                }
                return .finished
            case .reply:
                if companion.expression == .reply { return .reply }
                if companion.state == .stopped { return .stopped }
                if liveMic { return .listening }
                if sharing { return .sharing }
                return .idle
            case .question:
                return companion.state == .stopped ? .stopped : .waiting
            case .notPossible, .needsWholeRequest:
                return .blocked
            case .stopped, .takenOver:
                return .stopped
            case .paused:
                return .waiting
            }
        }

        // 13. Direct companion written reply (for standalone callers without a TaskView).
        if companion.expression == .reply { return .reply }

        // 14. Direct companion outcome (for standalone callers without a TaskView).
        switch companion.outcome {
        case .blocked: return .blocked
        case .unverified: return .unverified
        case .stopped: return .stopped
        case .finished: return .finished
        case nil: break
        }

        // 15. Watch terminal notices when no task outcome owns the HUD.
        if let watch {
            switch watch {
            case .finished: return .finished
            case .failed, .lost, .nothingRunning: return .blocked
            case .timedOut: return .stopped
            case .choosingWindow, .checking, .watching: break
            }
        }

        // 16. Continuous live mic listening, screen sharing, confirmed stop, or idle.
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
        case .watching: ("Watching", "eye")
        case .stopped: ("Stopped", "stop.circle.fill")
        case .blocked: ("Blocked", "exclamationmark.triangle.fill")
        case .unverified: ("Unverified", "questionmark.circle.fill")
        case .finished: ("Finished", "checkmark.circle.fill")
        case .reply: ("Written reply", "text.bubble.fill")
        case .requesting: ("Live capture requested", "circle.dotted")
        case .sharing: ("Sharing screen", "rectangle.inset.filled")
        case .noModel: ("No model connected", "cloud")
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

    private var hudMode: PipMode {
        activeMode == .guide ? .guide : .act
    }

    private var hudTaskRetired: Bool {
        guard companion.state == .idle, companion.outcome == nil, companion.expression == .neutral else {
            return false
        }
        return hiddenConversationReplyID != nil && hiddenConversationReplyID == activeEntryID
    }

    func hudActivity(reduceMotion: Bool = false) -> HUDActivity {
        HUDActivity.resolve(
            companion: companion,
            running: isRunning,
            voice: reviewedVoice.activity,
            hasSound: reviewedVoice.hasSound,
            reviewing: draft.pendingTranscript != nil || draft.reviewingVoice,
            liveMic: hudLiveMic,
            sharing: pipHasWindowFrame,
            requesting: (micEnabled && !hudLiveMic) || (screenCaptureEnabled && !pipHasWindowFrame),
            reduceMotion: reduceMotion,
            task: taskView,
            mode: hudMode,
            pendingReview: pendingApproval != nil || taskView.state == .asking || unresolvedIntentPanel.isPresenting,
            stopPending: correctionPhase == .draining,
            watch: pipWatch.screen?.phase,
            retired: hudTaskRetired
        )
    }
}
