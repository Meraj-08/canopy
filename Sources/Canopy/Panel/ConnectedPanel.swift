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
            main: session.preferredPlannerModel?.providerSpec,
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
            submitReviewed(text)
        case .correct, .keepWaiting, .editRequest, .dismissAppChoice, .chooseApp, .speak, .stopSpeaking:
            break
        case .stop:
            pending = true
            session.emergencyStop(reason: "Stopped")
        case .continueTask:
            if session.drivePause.reviewing {
                session.confirmPausedTask()
            } else {
                submitReviewed("Resume")
            }
        case .endTask:
            if session.isRunning { session.emergencyStop(reason: "Stopped") }
            else { session.discardPausedTask() }
        case .undo:
            session.requestUndo()
        case .tryAgain:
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
        let typed = text
        session.draft.text = typed
        guard session.draft.readyToSubmit(isPrivate: session.conversations.isPrivate) else { return }
        if !session.submitDraft() { session.draft.text = typed }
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
                     perform: apply) {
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

    private var panelMode: Binding<PipMode> {
        Binding(
            get: {
                if watching || session.pipWatch.phase != .closed { return .watch }
                return session.activeMode == .guide ? .guide : .act
            },
            set: { next in
                switch next {
                case .watch:
                    watching = true
                    session.pipWatch.prepare(session.pipWatchTarget())
                case .guide:
                    watching = false
                    session.selectMode(.guide)
                case .act:
                    watching = false
                    session.selectMode(returnMode == .guide ? .background : returnMode)
                }
            }
        )
    }

    private var actTitle: String {
        switch session.activeMode == .guide ? returnMode : session.activeMode {
        case .dryRun: "Preview"
        case .drive: "Drive"
        case .guide, .background: "Act"
        }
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
           notesNotice: PanelNotesLine.notice(session.appNotes.taskNotice), actTitle: actTitle) { EmptyView() }
        .onChange(of: session.activeMode) { _, mode in
            if mode != .guide { returnMode = mode }
        }
        .onAppear { if session.activeMode != .guide { returnMode = session.activeMode } }
        .onChange(of: session.taskView.state) { _, _ in
            if !session.isRunning, !session.taskView.isRunning { stopPending = false }
        }
    }

    private var panelMode: Binding<PipMode> {
        Binding(
            get: {
                if watching || session.pipWatch.phase != .closed { return .watch }
                return session.activeMode == .guide ? .guide : .act
            },
            set: { next in
                switch next {
                case .watch:
                    watching = true
                    session.pipWatch.prepare(session.pipWatchTarget())
                case .guide:
                    watching = false
                    session.selectMode(.guide)
                case .act:
                    watching = false
                    session.selectMode(returnMode == .guide ? .background : returnMode)
                }
            }
        )
    }

    private var actTitle: String {
        switch session.activeMode == .guide ? returnMode : session.activeMode {
        case .dryRun: "Preview"
        case .drive: "Drive"
        case .guide, .background: "Act"
        }
    }
}
