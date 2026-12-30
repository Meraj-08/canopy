import CanopyBrainClient
import CanopyCore
import CanopyOverlay
import CanopySpeech

/// Capture confirmation status for live microphone or screen sharing.
/// Kept orthogonal to Pip's primary task/outcome state so verified and pending
/// capture disclosures persist alongside tasks, approvals, and Stop.
enum HUDCaptureStatus: Equatable, Sendable {
    case off
    case requested
    case live
}

/// Shared projected status for collapsed Pip, expanded Pip, Workspace, and VoiceOver.
/// Derived strictly from structured runtime events — never from display prose or privacy facts.
struct HUDPresentation: Equatable, Sendable {
    static let spokenContinueInstructions = "Finish editing, then say Continue. Say Stop or Mic off at any time."
    static let controlsOnlyInstructions = "Say Stop or Mic off. Type Resume to continue."

    struct Label: Equatable, Sendable {
        let title: String
        let icon: String
    }

    let activity: HUDActivity
    let look: MascotExpression
    /// Primary short status title (e.g. "Working", "Waiting for review", "Stopped · Check window").
    let title: String
    /// SF Symbol matching the primary status.
    let icon: String
    /// Confirmed or pending live microphone status.
    let microphone: HUDCaptureStatus
    /// Confirmed or pending live screen-sharing status.
    let screen: HUDCaptureStatus
    /// Short persistent capture disclosure appended alongside another primary state
    /// (e.g. "Mic on", "Mic starting", "Screen shared", "Share starting").
    let captureDisclosure: String?
    /// Compact visible pill label, or nil when completely idle with no active capture or outcome.
    let compactLabel: Label?
    /// Unified VoiceOver value across collapsed Pip, expanded Pip, and Workspace.
    let accessibilityValue: String

    var startupAwareTitle: String? {
        guard activity == .requesting else { return compactLabel?.title }
        let startup = "Connecting… · Mic off"
        return captureDisclosure.map { startup + " · " + $0 } ?? startup
    }

    /// True whenever an explicit Stop control must stay reachable.
    let canStop: Bool
    /// True when local reviewed voice capture/review hides previous session details.
    let hidesSessionDetails: Bool
    /// True when a stop or interruption left an unresolved desktop/canvas effect needing inspection.
    let stoppedNeedsCheck: Bool

    static func resolve(
        companion: CompanionModel,
        running: Bool = false,
        voice: VoiceControlActivity = .idle,
        hasSound: Bool = false,
        reviewing: Bool = false,
        liveMic: Bool = false,
        reconnectingMic: Bool = false,
        controlsOnly: Bool = false,
        spokenContinue: Bool = false,
        canvasUnverified: Bool = false,
        sharing: Bool = false,
        requesting: Bool = false,
        sharingRequested: Bool = false,
        reduceMotion: Bool = false,
        task: TaskView? = nil,
        mode: PipMode = .act,
        pendingReview: Bool = false,
        stopPending: Bool = false,
        pausing: Bool = false,
        wasStopped: Bool = false,
        watch: WatchPhase? = nil,
        retired: Bool = false
    ) -> Self {
        // Handoff retains physical capture but discards samples until the new route is ready.
        let handoff = liveMic && reconnectingMic
        let micStatus: HUDCaptureStatus = liveMic ? .live : (requesting ? .requested : .off)
        let screenStatus: HUDCaptureStatus = sharing ? .live : (sharingRequested ? .requested : .off)
        let restricted = controlsOnly && liveMic && !handoff
        let resolved = HUDActivity.resolve(
            companion: companion,
            running: running,
            voice: handoff ? .idle : voice,
            hasSound: hasSound,
            reviewing: reviewing && !handoff,
            liveMic: liveMic && !handoff,
            sharing: sharing,
            requesting: micStatus == .requested,
            sharingRequested: sharingRequested,
            reduceMotion: reduceMotion,
            task: task,
            mode: mode,
            pendingReview: pendingReview,
            stopPending: stopPending || pausing,
            wasStopped: wasStopped,
            watch: watch,
            retired: retired
        )

        // Takeover feedback is pinned as a reply. It is not a new answer or an open command channel.
        let parked = restricted && task?.state == .ended(.takenOver) &&
            !pendingReview && !running && [.reply, .listening, .microphone, .stopped].contains(resolved)
        let activity: HUDActivity = parked ? .waiting : resolved
        let baseLabel = activity.label
        let title: String
        if parked {
            title = "Paused"
        } else if activity == .thinking && (stopPending || pausing) {
            title = pausing && !stopPending ? "Pausing" : "Stopping"
        } else if activity == .waiting, !retired, case .ended(.paused) = task?.state, !pendingReview, task?.state != .asking {
            title = "Paused"
        } else {
            title = baseLabel.title
        }

        var parts: [String] = []
        switch micStatus {
        case .live where handoff:
            parts.append("Mic on · Reconnecting")
        case .live where restricted:
            let instructions = spokenContinue ? spokenContinueInstructions : controlsOnlyInstructions
            parts.append("Mic on · " + (canvasUnverified ? "Check the drawing. Say Stop or Mic off." : instructions))
        case .live where activity != .listening && activity != .microphone:
            parts.append("Mic on")
        case .requested where activity != .requesting:
            parts.append("Mic requested")
        default:
            break
        }
        switch screenStatus {
        case .live where activity != .sharing:
            parts.append("Window capture active")
        case .requested where activity != .requestingScreen:
            parts.append("Window capture requested")
        default:
            break
        }
        let disclosure = parts.isEmpty ? nil : parts.joined(separator: " · ")

        let compactTitle: String?
        if activity == .idle {
            compactTitle = disclosure
        } else if let disclosure {
            compactTitle = "\(title) · \(disclosure)"
        } else {
            compactTitle = title
        }
        let compactLabel = compactTitle.map { Label(title: $0, icon: baseLabel.icon) }

        let capturingLocalVoice: Bool = switch voice {
        case .preparing, .listening, .transcribing: true
        default: false
        }
        let activeWatch: Bool = switch watch {
        case .checking, .watching: true
        default: false
        }
        let canStop = capturingLocalVoice || running || task?.isRunning == true ||
            micStatus != .off || screenStatus != .off || activeWatch || stopPending || pausing

        return HUDPresentation(
            activity: activity,
            look: activity.look,
            title: title,
            icon: baseLabel.icon,
            microphone: micStatus,
            screen: screenStatus,
            captureDisclosure: disclosure,
            compactLabel: compactLabel,
            accessibilityValue: compactTitle ?? "Ready",
            canStop: canStop,
            hidesSessionDetails: activity.hidesSessionDetails,
            stoppedNeedsCheck: activity == .stoppedUnverified
        )
    }
}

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

    static func panelLook(state: PanelState, mode: PipMode,
                          dictation: VoiceControlActivity = .idle,
                          hasPendingTranscript: Bool = false) -> MascotExpression {
        if state.stopPending, state.task.isRunning { return .thinking }
        if state.task.state == .asking { return .waitingApproval }
        if state.task.isRunning {
            return runningActivity(taskState: state.task.state, blocker: state.task.blocker,
                                   companionState: .idle, mode: mode).look
        }
        switch dictation {
        case .preparing: return .thinking
        case .listening: return .listening
        case .transcribing: return .working
        case .blocked: return .blocked
        case .cancelled: return .stopped
        case .idle, .readyForReview:
            if hasPendingTranscript { return .waitingApproval }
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
    case thinking, working, waiting, guiding, watching, stopped, stoppedUnverified, blocked, unverified, finished, reply
    case requesting, requestingScreen, sharing, noModel

    static func resolve(companion: CompanionModel, running: Bool = false,
                        voice: VoiceControlActivity = .idle, hasSound: Bool = false,
                        reviewing: Bool = false, liveMic: Bool = false, sharing: Bool = false,
                        requesting: Bool = false, sharingRequested: Bool = false,
                        reduceMotion: Bool = false, task: TaskView? = nil, mode: PipMode = .act,
                        pendingReview: Bool = false, stopPending: Bool = false,
                        wasStopped: Bool = false, watch: WatchPhase? = nil, retired: Bool = false) -> Self {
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
        if !isRunning && !liveMic && !sharing && !requesting && !sharingRequested {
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

        // 6. Awaiting live capture confirmation beats stale replies, outcomes and passive sharing.
        if requesting { return .requesting }
        if sharingRequested && !liveMic { return .requestingScreen }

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

        // 12. Current confirmed screen sharing stays visible over older idle outcomes/replies
        // (while liveMic takes the face if both are active, with screen persisted in HUDPresentation).
        if sharing && !liveMic {
            return .sharing
        }

        // 13. Structured task outcome when present and not retired.
        if !retired, case .ended(let end) = task?.state {
            let stopped = wasStopped || companion.state == .stopped || companion.outcome == .stopped
            switch end {
            case .mayHaveChanged, .sentNotChecked, .partly:
                // Never mask unverified, partial, or uncertain changes as clean Stopped or Done;
                // when stopped/interrupted, preserve both facts visibly and match PanelState (.unverified).
                return stopped ? .stoppedUnverified : .unverified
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

        // 14. Direct companion written reply (for standalone callers without a TaskView).
        if companion.expression == .reply { return .reply }

        // 15. Direct companion outcome (for standalone callers without a TaskView).
        switch companion.outcome {
        case .blocked: return .blocked
        case .unverified: return .unverified
        case .stopped: return .stopped
        case .finished: return .finished
        case nil: break
        }

        // 16. Watch terminal notices when no task outcome owns the HUD.
        if let watch {
            switch watch {
            case .finished: return .finished
            case .failed, .lost, .nothingRunning: return .blocked
            case .timedOut: return .stopped
            case .choosingWindow, .checking, .watching: break
            }
        }

        // 17. Continuous live mic listening, screen sharing, confirmed stop, or idle.
        if liveMic { return companion.expression == .micActivity && !reduceMotion ? .microphone : .listening }
        if sharing { return .sharing }
        if sharingRequested { return .requestingScreen }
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
        case .stoppedUnverified: ("Stopped · Check window", "questionmark.circle.fill")
        case .blocked: ("Blocked", "exclamationmark.triangle.fill")
        case .unverified: ("Unverified", "questionmark.circle.fill")
        case .finished: ("Finished", "checkmark.circle.fill")
        case .reply: ("Written reply", "text.bubble.fill")
        case .requesting: ("Mic requested", "mic")
        case .requestingScreen: ("Window capture requested", "rectangle.dashed")
        case .sharing: ("Window capture active", "rectangle.inset.filled")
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
    /// Physical capture stays live across a task socket handoff.
    var hudLiveMic: Bool { micEnabled && confirmedVoice != nil }
    var hudControlsOnly: Bool {
        listeningWhileTakenOver && hudLiveMic && voiceHandoff == nil
    }

    /// Live microphone was requested and is awaiting route/capture confirmation.
    var hudMicRequested: Bool { micEnabled && !hudLiveMic }
    /// The authorized stream published a local frame. This does not grant input or prove remote delivery.
    var hudSharingConfirmed: Bool { pipHasWindowFrame }
    /// Capture has been requested, but the stream is not publishing frames.
    var hudSharingRequested: Bool { screenCaptureEnabled && !hudSharingConfirmed }
    var hudLocalVoiceAvailable: Bool { !isRunning && !liveEnabled }

    private var hudMode: PipMode {
        activeMode == .guide ? .guide : .act
    }

    private var hudWasStopped: Bool {
        companion.state == .stopped || companion.outcome == .stopped ||
            connectionState == .stopped || stoppedWrite != nil
    }

    private var hudTaskRetired: Bool {
        guard companion.state == .idle, companion.outcome == nil, companion.expression == .neutral else {
            return false
        }
        return hiddenConversationReplyID != nil && hiddenConversationReplyID == activeEntryID
    }

    func hudPresentation(reduceMotion: Bool = false, stopPending: Bool = false) -> HUDPresentation {
        HUDPresentation.resolve(
            companion: companion,
            running: isRunning,
            voice: reviewedVoice.activity,
            hasSound: reviewedVoice.hasSound,
            reviewing: draft.pendingTranscript != nil || draft.reviewingVoice,
            liveMic: hudLiveMic,
            reconnectingMic: voiceHandoff != nil,
            controlsOnly: hudControlsOnly,
            spokenContinue: canSpeakContinue,
            canvasUnverified: drivePause.needsCanvasProof,
            sharing: hudSharingConfirmed,
            requesting: hudMicRequested,
            sharingRequested: hudSharingRequested,
            reduceMotion: reduceMotion,
            task: taskView,
            mode: hudMode,
            pendingReview: pendingApproval != nil || taskView.state == .asking || unresolvedIntentPanel.isPresenting,
            stopPending: stopPending,
            pausing: correctionPhase == .draining,
            wasStopped: hudWasStopped,
            watch: pipWatch.screen?.phase,
            retired: hudTaskRetired
        )
    }

    func hudActivity(reduceMotion: Bool = false) -> HUDActivity {
        hudPresentation(reduceMotion: reduceMotion).activity
    }
}
