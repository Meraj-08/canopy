import CanopyBrainClient
import CanopyCore
import SwiftUI

/// Canopy’s panel: ask, follow a task, and answer what stands in its way.
///
/// It draws only what `state` says and reports every click through `perform`.
/// `approval` is the place for a question about the next step (package C1).
///
/// The host owns the window. Clicks must miss anything outside this view's
/// frame. Escape while a task is running does not close the panel: the host
/// calls `perform(.stop)` on the second Escape and sets `stopPending` until
/// the session reports `TaskEnd.stopped`. This view never turns a pending
/// stop into the stopped screen by itself.
struct CommandPanel<Approval: View>: View {
    let state: PanelState
    @Binding var mode: PipMode
    @Binding var text: String
    let perform: (PanelAction) -> Void
    let approval: Approval
    var notesLine: String? = nil
    var notesNotice: String? = nil
    var width: CGFloat?

    init(state: PanelState, mode: Binding<PipMode>, text: Binding<String>, notesLine: String? = nil,
         notesNotice: String? = nil, width: CGFloat? = nil,
         perform: @escaping (PanelAction) -> Void,
         @ViewBuilder approval: () -> Approval) {
        self.state = state
        _mode = mode
        _text = text
        self.notesLine = notesLine
        self.notesNotice = notesNotice
        self.width = width
        self.perform = perform
        self.approval = approval()
    }



    var body: some View {
        PanelContent(state: state, isCompact: false, mode: $mode, text: $text, perform: perform,
                     approval: approval, notesLine: notesLine, notesNotice: notesNotice)
            .frame(width: width ?? (state.task.state == .asking ? state.approvalWidth : Theme.Size.panelWidth))
            .canopyPanelSurface(shadow: true)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Canopy’s panel")
            // While Pip works, Escape belongs to Stop alone. While choosing an app, Escape dismisses.
            .onExitCommand {
                if let ambiguous = state.ambiguousApp {
                    perform(.dismissAppChoice(id: ambiguous.id))
                } else if !state.task.isRunning {
                    perform(.closePanel)
                }
            }
    }
}

extension CommandPanel where Approval == EmptyView {
    init(state: PanelState, mode: Binding<PipMode>, text: Binding<String>, perform: @escaping (PanelAction) -> Void) {
        self.init(state: state, mode: mode, text: text, perform: perform) { EmptyView() }
    }
}

/// Shared by the panel and the menu bar popover.
struct PanelContent<Approval: View>: View {
    @Environment(\.pipTextZoom) private var zoom
    let state: PanelState
    /// The popover shows only the newest step.
    let isCompact: Bool
    @Binding var mode: PipMode
    @Binding var text: String
    let perform: (PanelAction) -> Void
    let approval: Approval
    var notesLine: String? = nil
    var notesNotice: String? = nil
    @KitState private var showsDirectCommands = false
    @KitState private var composerFocusRequest = 0

    private var presentation: PanelPresentation { PanelPresentation(state: state, mode: mode) }
    private var task: TaskView { state.task }
    private var side: CGFloat { isCompact ? 14 : Theme.Space.l }
    private var holdsPanel: Bool { presentation.holdsPanel }
    private var activeAmbiguousApp: PanelAppChoice? { presentation.activeAmbiguousApp }
    private var blocker: PanelMessage? { presentation.blocker }
    private var outcome: PanelMessage? { presentation.outcome }

    private func handle(_ action: PanelAction) {
        if action == .editRequest { composerFocusRequest += 1 }
        perform(action)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if notesLine != nil || notesNotice != nil {
                VStack(alignment: .leading, spacing: 2) {
                    if let notesLine {
                        Text(notesLine).accessibilityLabel(notesLine)
                    }
                    if let notesNotice {
                        Text(notesNotice).accessibilityLabel(notesNotice)
                    }
                }
                .font(zoom.font(.canopyCaption, size: 11, weight: .medium))
                .foregroundStyle(.canopyTextSecondary)
                .padding(.horizontal, side)
                .padding(.top, 12)
            }
            if holdsPanel {
                TaskHeader(task: task, stopPending: state.stopPending, perform: perform)
                    .padding(.horizontal, side).padding(.vertical, 14)
                line
            } else {
                topBar
            }
            VStack(alignment: .leading, spacing: Theme.Space.m) {
                if showsDirectCommands {
                    DirectCommandList(fill: { perform(.fillCommand($0)); showsDirectCommands = false },
                                      close: { showsDirectCommands = false })
                } else {
                    middle
                }
                if presentation.showsComposer {
                    PanelComposer(presentation: presentation, text: $text, focusRequest: composerFocusRequest, perform: handle)
                }
                if state.model == nil, task.state == .idle, task.blocker == nil, activeAmbiguousApp == nil,
                   !showsDirectCommands, mode != .watch {
                    connectLine
                }
            }
            .padding(.horizontal, side).padding(.vertical, 14)
            if task.state == .asking, !isCompact {
                approval.frame(width: state.approvalWidth)
            } else {
                approval
            }
            footer
        }
        .onChange(of: outcome?.title ?? blocker?.title ?? activeAmbiguousApp.map { _ in "Which one do you mean?" }) { _, title in
            if let title { AccessibilityNotification.Announcement(title).post() }
        }
        .onChange(of: task.blocker) { _, blocker in
            if blocker != .noModel { showsDirectCommands = false }
        }
    }

    private var line: some View { RowDivider(inset: 0) }

    // MARK: Parts, from top to bottom

    private var topBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: Theme.Space.s) {
                SegmentPicker.modes($mode)
                Spacer(minLength: 0)
                if !isCompact { modelTag }
            }
            .padding(.leading, side - 4).padding(.trailing, side - 6).padding(.vertical, 10)
            line
        }
    }

    private var modelTag: some View { ModelTag(place: state.modelPlace) { perform(.openModelSettings) } }

    @ViewBuilder private var middle: some View {
        if task.state == .idle, blocker == nil, activeAmbiguousApp == nil {
            Text(PanelCopy.headline(mode)).font(zoom.font(.canopyTitle, size: 17, weight: .semibold)).foregroundStyle(.canopyText)
                .accessibilityAddTraits(.isHeader)
        }
        if hasStory {
            AtMost(height: isCompact ? 170 : blocker == nil ? 300 : 170) {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.m) {
                        if !holdsPanel, !task.request.isEmpty {
                            Text(task.request).font(zoom.font(.canopyCallout, size: 12)).foregroundStyle(.canopyTextSecondary)
                                .lineLimit(2).help(task.request)
                                .accessibilityLabel("You asked: \(task.request)")
                        }
                        if let outcome { TaskOutcome(message: outcome) }
                        if showsSteps { TaskSteps(task: task, lastOnly: isCompact) }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .defaultScrollAnchor(task.isRunning ? .bottom : .top)
            }
        }
        if state.isPrivate {
            Text("Not saved").font(zoom.font(.canopyCallout, size: 12)).foregroundStyle(.canopyTextSecondary)
                .accessibilityLabel("Not saved")
        }
        if task.isRunning, task.state != .asking, let notice = task.notice {
            Text(notice).font(zoom.font(.canopyBody, size: 13)).foregroundStyle(.canopyText)
                .fixedSize(horizontal: false, vertical: true)
        }
        if let answer = task.liveAnswer { LiveAnswerRow(answer: answer) }
        if task.state == .asking {
            StepRow("Waiting for your answer", mark: .working)
            if isCompact {
                Text("Canopy is asking you something").font(zoom.font(.canopyBody, size: 13)).foregroundStyle(.canopyText)
            }
        }
        if let outcome, !outcome.choices.isEmpty || task.canUndo {
            HStack(spacing: Theme.Space.s) {
                ChoiceButtons(choices: outcome.choices, allowsPrimary: !presentation.blockerHoldsPrimary, perform: handle)
                if task.canUndo { Button("Undo") { perform(.undo) }.buttonStyle(.canopySecondary) }
            }
        }
        if let ambiguous = activeAmbiguousApp {
            AmbiguousAppChooser(choice: ambiguous,
                                isChoosingEnabled: presentation.canChooseAmbiguousApp,
                                choose: { handle(.chooseApp(id: $0, index: $1)) },
                                dismiss: { handle(.dismissAppChoice(id: $0)) })
        }
        if let blocker {
            MessageCard(blocker.title, message: blocker.line ?? "", tone: blocker.tone, symbol: blocker.symbol) {
                if !blocker.choices.isEmpty {
                    ChoiceButtons(choices: blocker.choices, offersDirectCommands: blocker.offersDirectCommands,
                                  showDirectCommands: { showsDirectCommands = true }, perform: handle)
                }
            }
        }
    }

    private var showsSteps: Bool {
        (!task.steps.isEmpty || task.state == .looking) && (!isCompact || task.isRunning)
    }

    private var hasStory: Bool { showsSteps || outcome != nil || (!holdsPanel && !task.request.isEmpty) }

    private var connectLine: some View {
        let start = mode == .guide ? "Canopy needs a model to guide you. " : "Canopy can follow direct commands. "
        let finish = mode == .guide ? "." : " for everything else."
        var words = AttributedString(start), link = AttributedString("Connect a model")
        link.link = URL(string: "canopy-panel:connect")
        link.foregroundColor = .canopyAccentText
        words += link + AttributedString(finish)
        return Text(words).font(zoom.font(.canopyCallout, size: 12)).foregroundStyle(.canopyTextSecondary)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.openURL, OpenURLAction { _ in perform(.connectModel); return .handled })
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 0) {
            line
            HStack(spacing: Theme.Space.s) {
                Text(footerWords).font(zoom.font(.canopyCallout, size: 12)).foregroundStyle(.canopyTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if isCompact { if !holdsPanel { modelTag } } else { moreMenu }
            }
            .padding(.leading, side).padding(.trailing, side - 6).padding(.vertical, 5)
            .frame(minHeight: 38)
            .background(.canopyWell)
        }
    }

    private var footerWords: String {
        let recipients = PanelCopy.recipients(state)
        if task.isRunning {
            let stopping = state.stopPending ? "Stopping… " : ""
            let rest = mode == .act ? "Esc twice also stops · \(PanelCopy.takeover)" : "Esc twice also stops"
            guard let recipients else { return stopping + rest }
            return stopping + rest + " · " + recipients
        }
        let place = task.app.map { "In \($0)" } ?? "Click a window first, or name an app."
        guard let recipients else { return place }
        return "\(place). \(recipients)"
    }

    @Environment(\.pipHideStopsWork) private var hideStopsWork

    private var moreMenu: some View {
        Menu {
            Button("New task") { perform(.newTask) }.disabled(task.isRunning)
            if state.supportsPrivateTasks {
                Button("New private task") { perform(.newPrivateTask) }.disabled(task.isRunning)
            }
            Button("History") { perform(.openHistory) }
            Button("Undo last change") { perform(.undo) }.disabled(!task.canUndo)
            Divider()
            Button(hideStopsWork || task.isRunning || state.isListening ? "Hide and stop" : "Hide Canopy") { perform(.hidePip) }
            Button("Settings…") { perform(.openSettings) }
        } label: {
            Label("More", systemImage: "ellipsis")
        }
        .menuStyle(.button)
        .buttonStyle(.canopyIcon)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("More")
        .help("More")
    }
}

/// A question asked while Pip works, and the answer as it arrives.
private struct LiveAnswerRow: View {
    @Environment(\.pipTextZoom) private var zoom
    let answer: LiveAnswer

    var body: some View {
        AtMost(height: 150) {
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: answer.question).font(zoom.font(.canopyCallout, size: 12)).foregroundStyle(.canopyTextSecondary)
                        .lineLimit(2).help(answer.question)
                    Text(verbatim: answer.text.isEmpty ? "Looking…" : answer.text)
                        .font(zoom.font(.canopyBody, size: 13)).foregroundStyle(.canopyText)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("You asked: \(answer.question)")
        .accessibilityValue(answer.text.isEmpty ? "Looking" : answer.text)
    }
}

/// Pip above the open panel. Pip's look always matches the state.
struct PipWithPanel<Approval: View>: View {
    let panel: CommandPanel<Approval>

    var body: some View {
        let look = panel.state.look(in: panel.mode)
        VStack(spacing: 6) {
            Button { panel.perform(.closePanel) } label: {
                Pip(look, isMoving: true).contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Close Canopy’s panel")
            .accessibilityLabel("Close Canopy’s panel")
            .accessibilityValue(look.label)
            panel
        }
    }
}
