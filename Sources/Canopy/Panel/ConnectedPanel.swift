import CanopyBrainClient
import CanopySpeech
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
    var listening = false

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
        state.approvalNeedsPicture = false
        state.supportsPrivateTasks = true
        state.isPrivate = session.conversations.isPrivate
        state.stopPending = stopPending && state.task.isRunning
        state.canSpeak = PanelVoiceClick.offers(holdToTalk: holdToTalk, canRecord: session.canRecord,
                                                running: session.isRunning, listening: listening)
        state.isListening = listening
        return state
    }

    var draftText: Binding<String> {
        Binding(get: { session.draft.text }, set: { session.draft.text = $0 })
    }

    /// Returns the stop flag after the click. A failed submit puts the typed text back.
    func perform(_ action: PanelAction) -> (stopPending: Bool, mode: PipMode) {
        var pending = stopPending
        var mode = mode
        switch action {
        case .submit(let text):
            if mode != .watch { submitReviewed(text) }
        case .correct(let text):
            if mode == .act, session.admitsLiveCorrections {
                let correction = session.correctionControlAvailable(text) ? text : "Instead, " + text
                submitReviewed(correction)
            }
        case .keepWaiting, .editRequest, .dismissAppChoice, .chooseApp, .speak, .stopSpeaking:
            break
        case .stop:
            pending = true
            session.emergencyStop(reason: "Stopped")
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
                session.emergencyStop(reason: "Stopped")
            } else {
                session.discardPausedTask()
            }
        case .undo:
            session.requestUndo()
        case .tryAgain:
            if mode == .watch { break }
            if session.draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                session.draft.text = session.taskView.request
            }
            submitReviewed(session.draft.text)
        case .guideInWriting:
            mode = .guide
        case .newTask:
            if !session.isRunning { session.draft.text = "" }
        case .newPrivateTask:
            if !session.isRunning { session.conversations.setPrivate(true) }
        case .connectModel, .chooseModel, .openModelSettings, .signIn, .replaceKey, .acceptCharges,
             .useLocalModel, .changeLimit, .allowAccessibility, .allowScreenRecording,
             .continueWithoutPicture, .usePicture, .shareNamesOnce, .shareNamesAlways, .declineSharing,
             .openSettings:
            openSettings()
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
        let reviewingVoice = session.voiceDraftReview.stage == .editing
        let interruptedWithoutCheckpoint = session.correctionPhase == .parked && session.pausedTask == nil
        PanelDraftGate.submit(text, draft: session.draft, isPrivate: session.conversations.isPrivate,
                              keepAfterRefusal: {
            !(reviewingVoice && session.voiceDraftReview.stage == .idle) &&
                !(interruptedWithoutCheckpoint && session.correctionPhase == .idle)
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
    private(set) var token: UUID?
    private let attached = PanelTalkAttachment()

    var listening: Bool { token != nil }
    /// False after this surface closes, until it is shown again.
    var acceptsTake: Bool { attached.value }

    /// Lets a panel that was closed start a new take when it is shown again.
    func attach() { attached.value = true }

    func begin(_ voice: VoiceSession, deliver: @escaping @MainActor (String) -> Void) -> Bool {
        guard attached.value else { return false }
        token = voice.beginClick(deliver)
        return token != nil
    }

    /// Drops a token the session has already ended or replaced.
    func sync(_ voice: VoiceSession) {
        guard let token else { return }
        if !voice.isActive || !voice.ownsShortcut(token) { self.token = nil }
    }

    /// Reviews the take this panel started. Any other active take is cancelled.
    func finish(_ voice: VoiceSession) {
        if let token, voice.ownsShortcut(token) {
            voice.endShortcut(token, review: true)
        } else if voice.isActive {
            voice.stop()
        }
        token = nil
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

    var body: some View {
        if let message = failure {
            Text(verbatim: message)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Progress and blocked states. A finished review and an ordinary stop stay quiet.
    private var failure: String? {
        if voice.status.isEmpty || voice.activity == .readyForReview { return nil }
        if voice.activity == .cancelled, voice.status == "Stopped." { return nil }
        return voice.status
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
                        draft.text = text
                        draft.pendingTranscript = nil
                        draft.reviewingVoice = true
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

    var body: some View {
        if session.drivePause.reviewing, session.pausedTask != nil {
            VStack(alignment: .leading, spacing: 4) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(session.taskSteps.indices.filter { !session.taskSteps[$0].done }, id: \.self) { index in
                            Text(verbatim: session.taskSteps[index].request)
                                .font(.caption)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(maxHeight: 140)
                if let correction = session.pendingCorrection {
                    Text(verbatim: correction).font(.caption.bold())
                }
                Text("You paused at least five minutes ago. Continue with the remaining steps above?")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(Theme.Space.l)
        }
    }
}

/// The question itself stays in the approval window. This only opens it.
private struct ApprovalArea: View {
    @ObservedObject var session: LiveSessionController

    var body: some View {
        if session.taskView.state == .asking || session.pendingApproval != nil {
            Button("Show the question") { session.bringPendingReviewForward() }
                .buttonStyle(.canopySecondary)
                .padding(Theme.Space.l)
                .accessibilityLabel("Show the question")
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
    @KitState private var returnMode = BrainExecutionMode.dryRun
    @KitState private var watchOpen = false
    @StateObject private var talk = PanelTalk()
    @AppStorage("canopy.holdToTalk") private var holdToTalk = false

    var body: some View {
        let link = connection
        VStack(alignment: .leading, spacing: 4) {
            LiveTranscriptLine(voice: session.reviewedVoice, continuousPartial: session.livePartialTranscript)
            VoiceFailureLine(voice: session.reviewedVoice)
            LessonPanelControls(session: session)
            CommandPanel(state: link.state, mode: panelMode, text: link.draftText,
                     notesLine: PanelNotesLine.sentence(session.appNotes.activeTaskAppName),
                     notesNotice: PanelNotesLine.notice(session.appNotes.taskNotice),
                     width: min(link.state.task.state == .asking ? link.state.approvalWidth : Theme.Size.panelWidth,
                                availableWidth),
                     actTitle: actTitle,
                     perform: apply, chooseExecutionMode: chooseExecution) {
            VStack(alignment: .leading, spacing: 0) {
                PauseReview(session: session)
                ApprovalArea(session: session)
                PairedWindowSharing(session: session, consent: session.pairedObservationConsent)
            }
        }
        }
        .onChange(of: session.taskView.state) { _, _ in clearStopIfIdle() }
        .onChange(of: session.isRunning) { _, _ in clearStopIfIdle() }
        .onChange(of: session.activeMode) { _, mode in
            if mode != .guide { returnMode = mode }
        }
        .onReceive(session.pipWatch.$phase) { phase in watchOpen = phase != .closed }
        .onAppear {
            talk.attach()
            if session.activeMode != .guide { returnMode = session.activeMode }
            watchOpen = session.pipWatch.phase != .closed
        }
        .onReceive(session.reviewedVoice.objectWillChange) { _ in talk.sync(session.reviewedVoice) }
        .onDisappear { talk.cancel(session.reviewedVoice) }
    }

    private var choice: PanelModeChoice {
        PanelModeChoice(returnMode: returnMode, watching: false, active: session.activeMode,
                        watchOpen: watchOpen)
    }

    private var panelMode: Binding<PipMode> {
        Binding(get: { choice.selection }, set: { applyMode($0) })
    }

    private var actTitle: String { choice.actTitle }

    private func applyMode(_ next: PipMode) {
        if next == .watch {
            session.pipWatch.prepare(session.pipWatchTarget())
            watchOpen = session.pipWatch.phase != .closed
            openPip()
            return
        }
        session.pipWatch.dismiss()
        watchOpen = false
        if let mode = choice.executionMode(for: next) { session.selectMode(mode) }
    }

    private func chooseExecution(_ mode: BrainExecutionMode) {
        session.pipWatch.dismiss()
        watchOpen = false
        if mode != .guide { returnMode = mode }
        session.selectMode(mode)
    }

    private var connection: PanelConnection {
        PanelConnection(session: session, stopPending: stopPending, mode: panelMode.wrappedValue, openPip: openPip,
                        openHistory: openHistory, openSettings: openSettings, hidePip: hidePip, closePanel: closePanel,
                        holdToTalk: holdToTalk, listening: talk.listening || session.reviewedVoice.isActive)
    }

    private func apply(_ action: PanelAction) {
        if handleVoice(action) { return }
        let next = connection.perform(action)
        stopPending = next.stopPending
        if next.mode == .guide { session.selectMode(.guide) }
    }

    private func handleVoice(_ action: PanelAction) -> Bool {
        switch action {
        case .speak:
            guard PanelVoiceClick.offers(holdToTalk: holdToTalk, canRecord: session.canRecord,
                                         running: session.isRunning, listening: false) else { return true }
            session.workspaceRecording = false
            _ = talk.begin(session.reviewedVoice) { text in session.draft.reviewShortcut(text) }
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
    @KitState private var returnMode = BrainExecutionMode.dryRun
    @KitState private var watchOpen = false
    @StateObject private var talk = PanelTalk()
    @AppStorage("canopy.holdToTalk") private var holdToTalk = false

    var body: some View {
        let link = PanelConnection(session: session, stopPending: stopPending, mode: panelMode.wrappedValue, openPip: openPip,
                                   openHistory: openHistory, openSettings: openSettings, hidePip: {}, closePanel: {},
                                   holdToTalk: holdToTalk, listening: talk.listening || session.reviewedVoice.isActive)
        VStack(alignment: .leading, spacing: 0) {
            MenuBarTranscriptReview(draft: session.draft)
            LiveTranscriptLine(voice: session.reviewedVoice, continuousPartial: session.livePartialTranscript)
            VoiceFailureLine(voice: session.reviewedVoice)
            MenuBarPanel(state: link.state, mode: panelMode, text: link.draftText, perform: { action in
            if handleVoice(action) { return }
            let next = link.perform(action)
            stopPending = next.stopPending
            if next.mode == .guide { session.selectMode(.guide) }
        }, notesLine: PanelNotesLine.sentence(session.appNotes.activeTaskAppName),
           notesNotice: PanelNotesLine.notice(session.appNotes.taskNotice), actTitle: actTitle,
           chooseExecutionMode: chooseExecution) {
            PauseReview(session: session)
        }
        }
        .onChange(of: session.activeMode) { _, mode in
            if mode != .guide { returnMode = mode }
        }
        .onReceive(session.pipWatch.$phase) { phase in watchOpen = phase != .closed }
        .onAppear {
            talk.attach()
            if session.activeMode != .guide { returnMode = session.activeMode }
            watchOpen = session.pipWatch.phase != .closed
        }
        .onReceive(session.reviewedVoice.objectWillChange) { _ in talk.sync(session.reviewedVoice) }
        .onDisappear { talk.cancel(session.reviewedVoice) }
        .onChange(of: session.taskView.state) { _, _ in
            if !session.isRunning, !session.taskView.isRunning { stopPending = false }
        }
    }

    private var choice: PanelModeChoice {
        PanelModeChoice(returnMode: returnMode, watching: false, active: session.activeMode,
                        watchOpen: watchOpen)
    }

    private var panelMode: Binding<PipMode> { Binding(get: { choice.selection }, set: { applyMode($0) }) }

    private var actTitle: String { choice.actTitle }

    private func applyMode(_ next: PipMode) {
        if next == .watch {
            session.pipWatch.prepare(session.pipWatchTarget())
            watchOpen = session.pipWatch.phase != .closed
            openPip()
            return
        }
        session.pipWatch.dismiss()
        watchOpen = false
        if let mode = choice.executionMode(for: next) { session.selectMode(mode) }
    }

    private func chooseExecution(_ mode: BrainExecutionMode) {
        session.pipWatch.dismiss()
        watchOpen = false
        if mode != .guide { returnMode = mode }
        session.selectMode(mode)
    }

    private func handleVoice(_ action: PanelAction) -> Bool {
        switch action {
        case .speak:
            guard PanelVoiceClick.offers(holdToTalk: holdToTalk, canRecord: session.canRecord,
                                         running: session.isRunning, listening: false) else { return true }
            session.workspaceRecording = false
            _ = talk.begin(session.reviewedVoice) { text in session.draft.reviewShortcut(text) }
            return true
        case .stopSpeaking:
            talk.finish(session.reviewedVoice)
            return true
        default:
            return false
        }
    }
}
