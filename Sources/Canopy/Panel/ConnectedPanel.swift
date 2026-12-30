import CanopyBrainClient
import CanopySpeech
import Combine
import SwiftUI

/// Facts and clicks for the panel and the menu bar. Both use the same session.
@MainActor
struct PanelConnection {
    let session: LiveSessionController
    var stopPending: Bool
    var mode: PipMode
    var openPip: () -> Void
    var openHistory: () -> Void
    var openSettings: () -> Void
    var hidePip: () -> Void
    var closePanel: () -> Void
    var holdToTalk = true
    var talk: PanelTalk?
    var presentationSurface: ResponseTiming.PresentationSurface? = nil

    var state: PanelState {
        var state = PanelState()
        state.task = PanelSessionFacts.task(session.taskView, sessionRunning: session.isRunning)
        let route = session.preferences.effective.providerChain
            .split(separator: ",").first.map { String($0).trimmingCharacters(in: .whitespaces) }
        state.model = PanelSessionFacts.model(
            connectedProviders: session.connectedProviders,
            active: session.plannerSwitch.active?.providerSpec,
            connectedRoute: route,
            localOnly: session.plannerLocalOnly)
        state.localModel = PanelSessionFacts.localModel(
            connectedProviders: session.connectedProviders, current: state.model)
        state.savedRecipients = PanelSessionFacts.recipients(
            specs: PanelSessionFacts.savedSpecs(
                preferred: session.preferredPlannerModel?.providerSpec,
                fallback: session.plannerFallback?.providerSpec,
                providerChain: session.preferences.effective.providerChain),
            localOnly: session.plannerLocalOnly)
        if !session.plannerLocalOnly {
            state.plannerCompanies = session.sharingPlannerCompanies
            state.checkerCompany = session.checkerRecipient?.name
        }
        // The session does not yet say whether a request was sent.
        state.requestSent = .unknown
        state.canCorrect = session.admitsLiveCorrections
        state.canAsk = session.liveViewUse.connected && session.taskStarted
        state.approvalNeedsPicture = false
        state.supportsPrivateTasks = true
        state.isPrivate = session.conversations.isPrivate
        state.stopPending = stopPending && state.task.isRunning
        let voice = session.reviewedVoice
        state.dictation = voice.activity
        state.hasPendingTranscript = session.draft.pendingTranscript != nil
        state.liveCapture = session.micEnabled && session.confirmedVoice != nil && !session.isRunning && session.pendingApproval == nil
        state.ownsDictation = talk?.owns(voice) == true
        state.canSpeak = PanelVoiceClick.offers(holdToTalk: holdToTalk, canRecord: session.canRecord,
                                                running: session.isRunning, listening: voice.isActive)
        return state
    }

    /// Both command surfaces render this copy. Actions still use the original session.
    fileprivate var displayedState: PanelState {
        var state = self.state
        if let text = session.panelReplyText, session.activeEntryID != nil {
            let display = session.replyDisplayText(text, streaming: false)
            if case .ended(.checked) = state.task.state {
                state.task.state = .ended(.checked(display))
            } else {
                state.task.state = .ended(.reply(display))
            }
        }
        return state
    }

    var draftText: Binding<String> {
        session.draft.editorText
    }

    /// Returns the stop flag after the click. A failed submit puts the typed text back.
    func perform(_ action: PanelAction) -> (stopPending: Bool, mode: PipMode) {
        var pending = stopPending
        var mode = mode
        switch action {
        case .fillCommand(let text):
            session.draft.load(text)
        case .submit(let text):
            if mode != .watch { submitReviewed(text) }
        case .correct(let text):
            if mode == .act, session.admitsLiveCorrections, !session.requiresLocalMemoryReply(text) {
                let correction = session.correctionControlAvailable(text) || session.asksLiveView(text) ? text : "Instead, " + text
                submitReviewed(correction)
            }
        case .keepWaiting, .editRequest, .dismissAppChoice, .chooseApp, .speak, .stopSpeaking:
            break
        case .stop:
            let inputMs = ResponseTiming.currentUserInputEventMs()
            pending = true
            session.stopTask(
                stopTiming: .init(inputMs: inputMs, surface: presentationSurface)
            )
        case .continueTask:
            // A paused lesson is still running, so an ordinary Resume command is refused.
            if session.lessonPaused {
                session.toggleLessonPause()
            } else if session.drivePause.reviewing {
                // Resume is its own command. It must not replace a typed correction.
                session.confirmPausedTask()
            } else {
                _ = session.submitCommand("Resume", mode: session.activeMode, notes: nil)
            }
        case .endTask:
            if session.isRunning || session.correctionPhase != .idle {
                let inputMs = ResponseTiming.currentUserInputEventMs()
                session.stopTask(
                    stopTiming: .init(inputMs: inputMs, surface: presentationSurface)
                )
            } else {
                session.discardPausedTask()
            }
        case .undo:
            session.requestUndo()
        case .tryAgain:
            if mode == .watch { break }
            if session.draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                guard session.restoreRequestForRetry() else { break }
            }
            submitReviewed(session.draft.text)
        case .guideInWriting:
            mode = .guide
        case .newTask:
            if !session.isRunning { session.draft.text = "" }
        case .newPrivateTask:
            if !session.isRunning { session.conversations.setPrivate(true) }
        case .connectModel, .chooseModel, .openModelSettings, .signIn, .replaceKey, .acceptCharges,
             .useLocalModel, .changeLimit, .allowAccessibility, .allowScreenRecording, .allowInputMonitoring,
             .continueWithoutPicture, .usePicture, .shareNamesOnce, .shareNamesAlways,
             .openSettings:
            openSettings()
        case .declineSharing:
            if session.taskView.blocker == .needsNamesAndText { session.taskView.blocker = nil }
        case .allowPointer:
            // Persist Act pointer access only; never silently resubmit or mutate the draft.
            if mode == .act { _ = session.allowPointer() }
        case .declinePointer:
            if mode == .act { session.declinePointer() }
        case .openHistory:
            openHistory()
        case .hidePip:
            hidePip()
        case .openPip:
            openPip()
        case .closePanel:
            closePanel()
        case .quit:
            NSApp.terminate(nil)
        }
        return (pending, mode)
    }

    /// Runs the open-draft review, then submits. A refused review keeps its notice and draft.
    private func submitReviewed(_ text: String) {
        // A late Return must not replace or reclassify the typed draft before
        // the recording ends and any competing transcript has been resolved.
        guard !session.reviewedVoice.isActive, session.draft.pendingTranscript == nil else { return }
        let reviewingVoice = session.voiceDraftReview.stage == .editing
        let interruptedWithoutCheckpoint = session.correctionPhase == .parked && session.pausedTask == nil
        let runningWithoutConnection = session.isRunning && session.connection == nil
        PanelDraftGate.submit(text, draft: session.draft, isPrivate: session.conversations.isPrivate,
                              keepAfterRefusal: {
            !(session.pendingMotion?.refusal.reviewDeadline != nil && MotionRefusal.matches(text)) &&
                !(reviewingVoice && session.voiceDraftReview.stage == .idle) &&
                !(interruptedWithoutCheckpoint && session.correctionPhase == .idle) &&
                !(session.taskView.blocker == .needsPointer && session.draft.text == text) &&
                !(runningWithoutConnection && !session.isRunning && session.pausedTask == nil && !session.draft.text.isEmpty) &&
                // Restoring an unchanged correction would invalidate the typed revision being checked.
                !(session.draftCheckTask != nil && LiveSessionController.draftCorrectionRequested(text)) &&
                !session.unresolvedIntentPanel.isPresenting &&
                session.draft.notice != LiveSessionController.pendingHistoryCheckDraftNotice &&
                session.draft.notice != LiveSessionController.unsupportedStrokeLengthClarification
        }) {
            session.submitDraft()
        }
    }
}

enum PanelVoiceClick {
    /// Click-to-record stays available when hold-to-talk is off, including while a take is in progress.
    static func offers(holdToTalk: Bool, canRecord: Bool, running: Bool, listening: Bool) -> Bool {
        !holdToTalk && (listening || (canRecord && !running))
    }
}

/// The click-to-talk take owned by one panel. Closing that panel cancels it.
@MainActor
final class PanelTalk: ObservableObject {
    @Published private(set) var token: UUID?
    private let attached = PanelTalkAttachment()

    private weak var recording: VoiceSession?
    var listening: Bool {
        guard let recording else { return false }
        return owns(recording) && recording.activity == .listening
    }
    /// False after this surface closes, until it is shown again.
    var acceptsTake: Bool { attached.value }

    /// Lets a panel that was closed start a new take when it is shown again.
    func attach() { attached.value = true }

    func begin(_ voice: VoiceSession, deliver: @escaping @MainActor (String) -> Void) -> Bool {
        guard attached.value, let started = voice.beginClick(deliver) else { return false }
        recording = voice
        token = started
        return true
    }

    func owns(_ voice: VoiceSession) -> Bool {
        guard let token else { return false }
        return voice.ownsShortcut(token)
    }

    /// The panels observe this owner. Forward the session's change so SwiftUI
    /// reads the new activity after the published value has been assigned.
    func sync(_ voice: VoiceSession) {
        objectWillChange.send()
        if token != nil && !owns(voice) { token = nil }
    }

    /// Reviews the take this panel started. Any other active take is cancelled.
    func finish(_ voice: VoiceSession) {
        if let token, recording === voice, listening {
            voice.endShortcut(token, review: true)
            return
        }
        if voice.isActive { voice.stop() }
        token = nil
    }

    /// A key panel may briefly order out to surrender keyboard focus on collapse.
    func hudDidDisappear(_ session: LiveSessionController) {
        guard session.hudVisible == false else { return }
        cancel(session.reviewedVoice)
    }

    /// Leaves no capture running after this panel is gone.
    func cancel(_ voice: VoiceSession) {
        attached.value = false
        if let token { voice.endShortcut(token, review: false) }
        token = nil
    }
}

private final class PanelTalkAttachment: @unchecked Sendable {
    var value = true
}

/// A permission or recognition failure from click-to-talk. Empty while the session is quiet.
/// Pause and handoff stay reachable while a guided lesson waits for a click.
struct LessonPanelControls: View {
    @ObservedObject var session: LiveSessionController

    var body: some View {
        if session.waitingForLessonClick || session.canHandoffLesson {
            HStack(spacing: 8) {
                if session.waitingForLessonClick {
                    Button("Pause") { session.toggleLessonPause() }
                        .help("Pause this lesson")
                }
                if session.canHandoffLesson {
                    Button("You do it") { session.requestLessonHandoff() }
                        .help("Ask Pip to take over from this step")
                }
            }
            .padding(.horizontal, 14)
        }
    }
}

struct LiveTranscriptLine: View {
    @ObservedObject var voice: VoiceSession
    var continuousPartial: String = ""

    private var text: String {
        if !voice.liveTranscript.isEmpty { return voice.liveTranscript }
        return continuousPartial
    }

    var body: some View {
        if !text.isEmpty {
            VStack(alignment: .leading, spacing: 2) {
                Text("Hearing")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(verbatim: text)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Hearing: \(text)")
        }
    }
}

struct VoiceFailureLine: View {
    @ObservedObject var voice: VoiceSession
    @ObservedObject var draft: GoalDraft
    let openVoiceSettings: () -> Void

    var body: some View {
        if let message {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: message)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if voice.activity == .blocked {
                    Button("Voice settings…", action: openVoiceSettings).buttonStyle(.link)
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    var message: String? {
        switch voice.activity {
        case .idle: return nil
        case .readyForReview:
            guard draft.reviewingVoice, draft.pendingTranscript == nil, draft.notice.isEmpty, !draft.text.isEmpty else { return nil }
            return "Review your draft, then use the send arrow."
        default: return voice.status.isEmpty ? nil : voice.status
        }
    }
}

/// Use or discard a transcript that arrived while a draft was already typed.
struct MenuBarTranscriptReview: View {
    @ObservedObject var draft: GoalDraft

    var body: some View {
        if let text = draft.pendingTranscript {
            VStack(alignment: .leading, spacing: 4) {
                Text("Transcript").font(.caption.weight(.semibold))
                Text(verbatim: text).font(.caption).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Use transcript") {
                        draft.loadTranscript(text)
                    }
                    Button("Discard transcript") { draft.pendingTranscript = nil }
                }
            }
            .padding(14)
        }
    }
}

/// Remaining steps and a staged correction, shown before an older pause can be confirmed.
struct PauseReview: View {
    @ObservedObject var session: LiveSessionController
    var includesSteps = true

    var body: some View {
        if session.showsPausedTaskReview {
            VStack(alignment: .leading, spacing: 4) {
                let remaining = session.taskSteps.indices.filter { !session.taskSteps[$0].done }
                if let placement = session.drivePause.placementReview {
                    if placement == session.pendingPlacementReview {
                        Text(verbatim: "\(placement.target.app) · Window \(placement.target.window)")
                        Text(verbatim: placement.request).font(.caption.bold())
                        Text("Continue with this window placement?").font(.caption)
                    } else {
                        Text("The change was revised. Select Continue to review it.").font(.caption)
                    }
                } else {
                    if includesSteps && !remaining.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 4) {
                                ForEach(remaining, id: \.self) { index in
                                    Text(verbatim: session.taskSteps[index].request)
                                        .font(.caption)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .frame(maxHeight: 140)
                    }
                    if let correction = session.pendingCorrection {
                        Text(verbatim: correction).font(.caption.bold())
                    }
                    Text(remaining.isEmpty
                         ? "You paused at least five minutes ago. Continue the paused task?"
                         : "You paused at least five minutes ago. Continue with the remaining steps above?")
                        .font(.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.l)
        }
    }
}

struct ConnectedCommandPanel: View {
    @ObservedObject var session: LiveSessionController
    var openPip: () -> Void
    var openHistory: () -> Void
    var openSettings: () -> Void
    var hidePip: () -> Void
    var closePanel: () -> Void
    var availableWidth: CGFloat = Theme.Size.panelWidth
    @KitState private var stopPending = false
    @KitState private var watchOpen = false
    @ObservedObject var talk: PanelTalk
    @AppStorage("canopy.holdToTalk") private var holdToTalk = false

    var body: some View {
        let link = connection
        let state = link.displayedState
        let panelWidth = min(state.task.state == .asking ? state.approvalWidth : Theme.Size.panelWidth,
                             availableWidth)
        VStack(alignment: .leading, spacing: 4) {
            PipLiveVoiceControl(session: session, openSettings: openSettings)
                .frame(width: panelWidth, alignment: .leading)
            LiveTranscriptLine(voice: session.reviewedVoice, continuousPartial: session.livePartialTranscript)
            if session.hudLocalVoiceAvailable {
                VoiceFailureLine(voice: session.reviewedVoice, draft: session.draft) {
                    session.requestVoiceSettings()
                    openSettings()
                }
            }
            LessonPanelControls(session: session)
            RestartRecoveryReview(session: session)
            CommandPanel(state: state, mode: panelMode, text: link.draftText,
                     notesLine: PanelNotesLine.sentence(session.appNotes.activeTaskAppName),
                     notesNotice: PanelNotesLine.notice(session.appNotes.taskNotice),
                     width: panelWidth,
                     perform: apply) {
            VStack(alignment: .leading, spacing: 0) {
                PauseReview(session: session)
                HistoryCheckNotice(session: session)
                PairedWindowSharing(session: session, consent: session.pairedObservationConsent)
            }
        }
        }
        .onChange(of: session.taskView.state) { _, _ in clearStopIfIdle() }
        .onChange(of: session.isRunning) { _, _ in clearStopIfIdle() }
        .onReceive(session.pipWatch.$phase) { phase in watchOpen = phase != .closed }
        .onAppear {
            talk.attach()
            watchOpen = session.pipWatch.phase != .closed
        }
        .onReceive(session.reviewedVoice.objectWillChange) { _ in talk.sync(session.reviewedVoice) }
        .onReceive(session.draft.$pendingTranscript.dropFirst()) { _ in talk.objectWillChange.send() }
    }

    private var panelMode: Binding<PipMode> {
        // `watchOpen` redraws this view. The session decides which mode is shown.
        Binding(get: { watchOpen ? .watch : session.chosenMode }, set: { session.chooseMode($0, openPip: openPip) })
    }

    private var connection: PanelConnection {
        PanelConnection(session: session, stopPending: stopPending, mode: panelMode.wrappedValue, openPip: openPip,
                        openHistory: openHistory, openSettings: openSettings, hidePip: hidePip, closePanel: closePanel,
                        holdToTalk: holdToTalk, talk: talk,
                        presentationSurface: .assistantPanel)
    }

    private func apply(_ action: PanelAction) {
        if handleVoice(action) { return }
        let next = connection.perform(action)
        stopPending = next.stopPending
        if action == .guideInWriting { session.selectMode(.guide) }
    }

    private func handleVoice(_ action: PanelAction) -> Bool {
        switch action {
        case .speak:
            guard PanelVoiceClick.offers(holdToTalk: holdToTalk, canRecord: session.canRecord,
                                         running: session.isRunning, listening: false) else { return true }
            session.workspaceRecording = false
            _ = talk.begin(session.reviewedVoice) { text in session.draft.reviewShortcut(text, take: session.reviewedVoice.deliveringTake) }
            return true
        case .stopSpeaking:
            talk.finish(session.reviewedVoice)
            return true
        default:
            return false
        }
    }

    private func clearStopIfIdle() {
        if !session.isRunning, !session.taskView.isRunning { stopPending = false }
    }
}

struct ConnectedMenuBar: View {
    @ObservedObject var session: LiveSessionController
    var openPip: () -> Void
    var openHistory: () -> Void
    var openSettings: () -> Void
    @KitState private var stopPending = false
    @KitState private var watchOpen = false
    @StateObject private var talk = PanelTalk()
    @AppStorage("canopy.holdToTalk") private var holdToTalk = false

    var body: some View {
        let link = PanelConnection(session: session, stopPending: stopPending, mode: panelMode.wrappedValue, openPip: openPip,
                                   openHistory: openHistory, openSettings: openSettings, hidePip: {}, closePanel: {},
                                   holdToTalk: holdToTalk, talk: talk)
        VStack(alignment: .leading, spacing: 0) {
            MenuBarTranscriptReview(draft: session.draft)
            LiveTranscriptLine(voice: session.reviewedVoice, continuousPartial: session.livePartialTranscript)
            if session.hudLocalVoiceAvailable {
                VoiceFailureLine(voice: session.reviewedVoice, draft: session.draft) {
                    session.requestVoiceSettings()
                    openSettings()
                }
            }
            RestartRecoveryReview(session: session)
            MenuBarPanel(state: link.displayedState, mode: panelMode, text: link.draftText, perform: { action in
            if handleVoice(action) { return }
            let next = link.perform(action)
            stopPending = next.stopPending
            if action == .guideInWriting { session.selectMode(.guide) }
        }, notesLine: PanelNotesLine.sentence(session.appNotes.activeTaskAppName),
           notesNotice: PanelNotesLine.notice(session.appNotes.taskNotice)) {
            VStack(alignment: .leading, spacing: 0) {
                PauseReview(session: session)
                HistoryCheckNotice(session: session)
            }
        }
        }
        .onReceive(session.pipWatch.$phase) { phase in watchOpen = phase != .closed }
        .onAppear {
            talk.attach()
            watchOpen = session.pipWatch.phase != .closed
        }
        .onReceive(session.reviewedVoice.objectWillChange) { _ in talk.sync(session.reviewedVoice) }
        .onReceive(session.draft.$pendingTranscript.dropFirst()) { _ in talk.objectWillChange.send() }
        .onDisappear { talk.cancel(session.reviewedVoice) }
        .onChange(of: session.taskView.state) { _, _ in
            if !session.isRunning, !session.taskView.isRunning { stopPending = false }
        }
    }

    private var panelMode: Binding<PipMode> {
        // `watchOpen` redraws this view. The session decides which mode is shown.
        Binding(get: { watchOpen ? .watch : session.chosenMode }, set: { session.chooseMode($0, openPip: openPip) })
    }

    private func handleVoice(_ action: PanelAction) -> Bool {
        switch action {
        case .speak:
            guard PanelVoiceClick.offers(holdToTalk: holdToTalk, canRecord: session.canRecord,
                                         running: session.isRunning, listening: false) else { return true }
            session.workspaceRecording = false
            _ = talk.begin(session.reviewedVoice) { text in session.draft.reviewShortcut(text, take: session.reviewedVoice.deliveringTake) }
            return true
        case .stopSpeaking:
            talk.finish(session.reviewedVoice)
            return true
        default:
            return false
        }
    }
}
