import CanopyBrainClient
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
            main: PanelSessionFacts.savedRoute(
                preferred: session.preferredPlannerModel?.providerSpec,
                providerChain: session.preferences.effective.providerChain),
            backup: session.plannerFallback?.providerSpec,
            localOnly: session.plannerLocalOnly)
        // The session does not yet say whether a request was sent.
        state.requestSent = .unknown
        // A running correction would call submitDraft. There is no pause-then-correct path.
        state.canCorrect = false
        state.approvalNeedsPicture = false
        state.supportsPrivateTasks = true
        state.isPrivate = session.conversations.isPrivate
        state.stopPending = stopPending && state.task.isRunning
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
        case .correct, .keepWaiting, .editRequest, .dismissAppChoice, .chooseApp, .speak, .stopSpeaking:
            break
        case .stop:
            pending = true
            session.emergencyStop(reason: "Stopped")
        case .continueTask:
            // Resume is its own command. It must not replace a typed correction.
            if session.drivePause.reviewing {
                session.confirmPausedTask()
            } else {
                _ = session.submitCommand("Resume", mode: session.activeMode, notes: nil)
            }
        case .endTask:
            if session.isRunning { session.emergencyStop(reason: "Stopped") }
            else { session.discardPausedTask() }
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
        PanelDraftGate.submit(text, draft: session.draft, isPrivate: session.conversations.isPrivate) {
            session.submitDraft()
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
    @KitState private var watching = false

    var body: some View {
        let link = connection
        CommandPanel(state: link.state, mode: panelMode, text: link.draftText,
                     notesLine: PanelNotesLine.sentence(session.appNotes.activeTaskAppName),
                     notesNotice: PanelNotesLine.notice(session.appNotes.taskNotice),
                     width: min(link.state.task.state == .asking ? link.state.approvalWidth : Theme.Size.panelWidth,
                                availableWidth),
                     actTitle: actTitle,
                     perform: apply, chooseExecutionMode: chooseExecution) {
            ApprovalArea(session: session)
        }
        .onChange(of: session.taskView.state) { _, _ in clearStopIfIdle() }
        .onChange(of: session.isRunning) { _, _ in clearStopIfIdle() }
        .onChange(of: session.activeMode) { _, mode in
            if mode != .guide { returnMode = mode }
            if mode != .guide { watching = false }
        }
        .onAppear { if session.activeMode != .guide { returnMode = session.activeMode } }
    }

    private var choice: PanelModeChoice {
        PanelModeChoice(returnMode: returnMode, watching: watching, active: session.activeMode,
                        watchOpen: session.pipWatch.phase != .closed)
    }

    private var panelMode: Binding<PipMode> {
        Binding(get: { choice.selection }, set: { applyMode($0) })
    }

    private var actTitle: String { choice.actTitle }

    private func applyMode(_ next: PipMode) {
        if next == .watch {
            watching = true
            session.pipWatch.prepare(session.pipWatchTarget())
            openPip()
            return
        }
        watching = false
        if let mode = choice.executionMode(for: next) { session.selectMode(mode) }
    }

    private func chooseExecution(_ mode: BrainExecutionMode) {
        watching = false
        if mode != .guide { returnMode = mode }
        session.selectMode(mode)
    }

    private var connection: PanelConnection {
        PanelConnection(session: session, stopPending: stopPending, mode: panelMode.wrappedValue, openPip: openPip,
                        openHistory: openHistory, openSettings: openSettings, hidePip: hidePip, closePanel: closePanel)
    }

    private func apply(_ action: PanelAction) {
        let next = connection.perform(action)
        stopPending = next.stopPending
        if next.mode == .guide { session.selectMode(.guide) }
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
    @KitState private var watching = false

    var body: some View {
        let link = PanelConnection(session: session, stopPending: stopPending, mode: panelMode.wrappedValue, openPip: openPip,
                                   openHistory: openHistory, openSettings: openSettings, hidePip: {}, closePanel: {})
        MenuBarPanel(state: link.state, mode: panelMode, text: link.draftText, perform: { action in
            let next = link.perform(action)
            stopPending = next.stopPending
            if next.mode == .guide { session.selectMode(.guide) }
        }, notesLine: PanelNotesLine.sentence(session.appNotes.activeTaskAppName),
           notesNotice: PanelNotesLine.notice(session.appNotes.taskNotice), actTitle: actTitle,
           chooseExecutionMode: chooseExecution) { EmptyView() }
        .onChange(of: session.activeMode) { _, mode in
            if mode != .guide { returnMode = mode }
        }
        .onAppear { if session.activeMode != .guide { returnMode = session.activeMode } }
        .onChange(of: session.taskView.state) { _, _ in
            if !session.isRunning, !session.taskView.isRunning { stopPending = false }
        }
    }

    private var choice: PanelModeChoice {
        PanelModeChoice(returnMode: returnMode, watching: watching, active: session.activeMode,
                        watchOpen: session.pipWatch.phase != .closed)
    }

    private var panelMode: Binding<PipMode> { Binding(get: { choice.selection }, set: { applyMode($0) }) }

    private var actTitle: String { choice.actTitle }

    private func applyMode(_ next: PipMode) {
        if next == .watch {
            watching = true
            session.pipWatch.prepare(session.pipWatchTarget())
            openPip()
            return
        }
        watching = false
        if let mode = choice.executionMode(for: next) { session.selectMode(mode) }
    }

    private func chooseExecution(_ mode: BrainExecutionMode) {
        watching = false
        if mode != .guide { returnMode = mode }
        session.selectMode(mode)
    }
}
