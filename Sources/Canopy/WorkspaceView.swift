import CanopyBrainClient
import CanopyCore
import CanopySpeech
import SwiftUI

/// Shared by the editor and the review sheet. No mode, grant or submit callback.
@MainActor
final class GoalDraft: ObservableObject {
    @Published var history = false
    @Published var prompts = false
    @Published var claudeExternalAgent = false
    @Published var voice = MascotExpression.VoiceActivity.idle
    private(set) var revision = UUID()
    private var typedRevision: UUID?
    // $text publishes before revision changes, so observers need the assignment's origin.
    private(set) var assigningEditorText = false
    private var followUpEditRevision: UUID?
    var followUpReview: TaskFollowUpReview?
    var needsFollowUpWindow = false
    @Published var text = "" {
        didSet {
            voiceHints.staged = nil
            revision = UUID()
            needsFollowUpWindow = false
            if text.isEmpty { followUpReview = nil }
            if openLookup != nil {
                openLookup?.cancel()
                openLookup = nil
                notice = ""
            }
        }
    }
    private(set) var openLookup: Task<Void, Never>?
    @Published var notice = ""

    @Published var pendingTranscript: String? {
        didSet { voiceHints.pending = nil }
    }
    let voiceHints = VoiceHintStore()
    var voiceHint: VoiceHint? {
        guard pendingTranscript == nil, reviewingVoice else { return nil }
        return voiceHints.current()
    }

    @Published var reviewingVoice = false
    var onRequestRefused: ((String) -> Void)?

    /// A resolved alias replaces the draft for review. Only a further explicit
    /// submission of the canonical goal can enter the normal execution path.
    func readyToSubmit(isPrivate: Bool, resolve: @escaping @Sendable (String) async -> String? = OpenGoalReview.resolve) -> Bool {
        openLookup?.cancel()
        openLookup = nil
        guard RequestGuard.allows(text) else {
            onRequestRefused?(text)
            notice = RequestGuard.refusal
            return false
        }
        let refusal = "Canopy needs one supported app. Web links and mail drafts are unavailable. Nothing was sent."
        switch OpenGoalReview.check(text, isPrivate: isPrivate) {
        case .unchanged:
            return true
        case .refused:
            notice = isPrivate ? "Open is unavailable in private mode. Nothing was sent." : refusal
        case .lookup(let name):
            notice = "Checking application names on this Mac…"
            openLookup = Task { [weak self] in
                let goal = await resolve(name)
                guard !Task.isCancelled, let self else { return }
                openLookup = nil
                if let goal { load(goal) } else { notice = refusal }
            }
        }
        return false
    }

    /// The introduction borrows the composer synchronously. Its request must
    /// neither consume the panel review nor renew it when the draft returns.
    func withIntroductionRequest(_ request: String, perform: () -> Bool) -> Bool {
        let original = text
        let review = followUpReview
        let reviewNotice = notice
        let wasEditing = editedFollowUp
        defer {
            text = original
            followUpReview = review
            if review != nil { notice = reviewNotice }
            if wasEditing { followUpEditRevision = revision }
        }
        followUpReview = nil
        text = request
        return perform()
    }

    func loadTranscript(_ transcript: String) {
        let hint = pendingTranscript == transcript ? voiceHints.pending : nil
        load(transcript, voiceDerived: true)
        voiceHints.staged = hint
        pendingTranscript = nil
    }

    func resetVoiceReview() {
        voiceHints.stage(nil, pendingReview: false)
        pendingTranscript = nil
        reviewingVoice = false
    }

    /// Only an editor can start a typed draft. Every other assignment advances
    /// revision without carrying eligibility, even if a retry restores the same text.
    var editorText: Binding<String> {
        Binding(get: { self.text }, set: { value in
            guard !value.utf8.elementsEqual(self.text.utf8) else { return }
            let typed = self.text.isEmpty || self.isTypedSubmission(self.text)
            self.assigningEditorText = true
            self.text = value
            self.assigningEditorText = false
            // An edit can revise a proposal but never makes a generated goal typed.
            if self.followUpReview != nil { self.followUpEditRevision = self.revision }
            if value.isEmpty {
                self.reviewingVoice = false
            } else if typed && !self.reviewingVoice && self.pendingTranscript == nil {
                self.typedRevision = self.revision
            }
        })
    }

    var editedFollowUp: Bool {
        followUpReview != nil && followUpEditRevision == revision && !reviewingVoice && pendingTranscript == nil
    }

    func isTypedSubmission(_ request: String) -> Bool {
        typedRevision == revision && !reviewingVoice && pendingTranscript == nil && text == request
    }

    func load(_ source: String, voiceDerived: Bool = false) {
        followUpReview = nil
        reviewingVoice = voiceDerived
        text = source
        notice = "Review the goal and mode before submitting. Nothing has been sent."
    }

    func openURL(_: URL) {
        // Even if Launch Services delivers a stale registration, never interpret
        // the URL as a command, a prompt, a mode change or a window identifier.
        notice = "Canopy doesn’t accept commands from links."
    }
}

@MainActor
enum WorkspaceDraftGate {
    static func submit(_ session: LiveSessionController, destination: UUID?, openAssistant: (() -> Void)?) -> Bool {
        let draft = session.draft
        guard session.canSubmitDraft, draft.pendingTranscript == nil,
              draft.readyToSubmit(isPrivate: session.conversations.isPrivate) else { return false }
        // Only a focus request from this submission may open the nonactivating
        // panel. Keep the same typed draft and wait for an explicit panel submit.
        draft.needsFollowUpWindow = false
        if session.submitDraft(destination: destination) { return true }
        if draft.needsFollowUpWindow || session.taskView.blocker != nil {
            openAssistant?()
        }
        return false
    }
}

struct WorkspaceView: View {
    @ObservedObject var liveSession: LiveSessionController
    var shortcut: AssistantShortcutController? = nil
    var openAssistant: (() -> Void)? = nil
    var openSettings: (() -> Void)? = nil

    var body: some View {
        ConversationWorkspace(session: liveSession, store: liveSession.conversations, draft: liveSession.draft, voice: liveSession.reviewedVoice,
                              shortcut: shortcut, openAssistant: openAssistant, openSettings: openSettings)
            .frame(minWidth: 740, idealWidth: 1080, minHeight: 560, idealHeight: 760)
    }
}

@MainActor
private final class WorkspacePresentation: ObservableObject {
    @Published var sidebarVisible = false
    @Published var sheet: WorkspaceSheet?
    @Published var clearHistory = false
    @Published var privacyConfirmation = false
    @Published var voiceOpen = false
    @Published var scrollRequest = UUID()
    @Published var scrollEntry: UUID?
    @Published var navigation: WorkspaceNavigation?
    var historyDestination: WorkspaceNavigation?
    @Published var discardDraft = false
}

private enum WorkspaceNavigation {
    case newChat
    case select(chat: UUID, entry: UUID?)
}

private enum WorkspaceSheet: String, Identifiable {
    case prompts, claude, history, receipts, browser, diagnostics, model
    var id: Self { self }
}

private struct ConversationWorkspace: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var store: ConversationStore
    @ObservedObject var draft: GoalDraft
    @ObservedObject var voice: VoiceSession
    var shortcut: AssistantShortcutController? = nil
    var openAssistant: (() -> Void)?
    var openSettings: (() -> Void)?

    @StateObject private var presentation = WorkspacePresentation()
    @FocusState private var composerFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var capturing: Bool { voice.isActive }

    private var hasDraft: Bool {
        !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.pendingTranscript != nil
    }

    private var locked: Bool { session.isRunning || session.liveEnabled || capturing }

    private var activeChat: Conversation? {
        guard session.isRunning, let id = session.activeEntryID else { return nil }
        return store.conversations.first { chat in chat.entries.contains { $0.id == id } }
    }

    var body: some View {
        HStack(spacing: 0) {
            if presentation.sidebarVisible {
                WorkspaceSidebar(store: store, locked: locked, hasDraft: hasDraft,
                                 newChat: { navigate(.newChat) }, selectChat: { navigate(.select(chat: $0, entry: nil)) },
                                 showHistory: { presentation.sheet = .history },
                                 changePrivacy: { presentation.privacyConfirmation = true })
                    .id(store.isPrivate)
                    .frame(width: 228)
                Rectangle().fill(.primary.opacity(0.10)).frame(width: 1)
            }
            VStack(spacing: 0) {
                header
                if let error = store.storageError {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.callout)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(.orange.opacity(0.12))
                }
                HistoryCheckNotice(session: session)
                WorkspaceTranscript(session: session, store: store,
                                    scrollRequest: presentation.scrollRequest, scrollEntry: presentation.scrollEntry,
                                    stageDraft: stageDraft,
                                    reuse: reuse,
                                    openDiagnostics: { presentation.sheet = .diagnostics })
                    .id(store.selectedID)
                    .frame(maxHeight: .infinity)
                composerArea
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(WorkspaceColors.canvas(scheme))
        }
        .background(WorkspaceColors.canvas(scheme))
        .tint(WorkspaceColors.accent(scheme))
        .onOpenURL { draft.openURL($0) }
        .onAppear(perform: showRequestedHistory)
        .onChange(of: draft.history) { _, _ in showRequestedHistory() }
        .sheet(item: $presentation.sheet, onDismiss: {
            if let destination = presentation.historyDestination {
                presentation.historyDestination = nil
                navigate(destination)
            }
        }, content: sheet)
        .confirmationDialog("Discard the unsent draft?", isPresented: $presentation.discardDraft, titleVisibility: .visible) {
            Button("Discard and continue", role: .destructive) {
                if let request = presentation.navigation { performNavigation(request) }
                presentation.navigation = nil
            }
            Button("Keep editing", role: .cancel) { presentation.navigation = nil }
        } message: {
            Text("The current draft and any unreviewed transcript will be cleared before changing chats.")
        }
        .confirmationDialog("Clear all saved conversations?", isPresented: $presentation.clearHistory, titleVisibility: .visible) {
            Button("Clear conversations", role: .destructive) {
                guard !locked else { return }
                store.clear()
            }
        } message: {
            Text("This removes saved conversations and their task timelines from this Mac, and discards the current unsent draft. Older run receipts are managed in Saved receipts.")
        }
        .confirmationDialog(store.isPrivate ? "Leave private mode?" : "Start private mode?",
                            isPresented: $presentation.privacyConfirmation, titleVisibility: .visible) {
            Button(store.isPrivate ? "Leave private mode" : "Start private mode") {
                guard !locked else { return }
                resetComposerPresentation()
                store.setPrivate(!store.isPrivate)
            }
        } message: {
            Text(store.isPrivate
                 ? "Your private conversation and unsent draft will be discarded."
                 : "This starts a new private conversation and discards the current unsent draft. Your selected planner and transcription settings still apply.")
        }
        .onChange(of: session.contextRevision) { _, _ in resetComposerPresentation() }
        .onChange(of: session.isRunning) { _, running in
            if running {
                presentation.voiceOpen = false
                if presentation.sheet == .prompts { presentation.sheet = nil }
            }
        }
    }

    private var header: some View {
        ZStack {
            Menu {
                Button("New Chat") { navigate(.newChat) }.disabled(locked)
                Button("Task history") { presentation.sheet = .history }
                Button(presentation.sidebarVisible ? "Hide conversations" : "Show conversations", action: toggleSidebar)
            } label: {
                VStack(spacing: 3) {
                    CanopyHUDCloud(activity: .idle)
                        .scaleEffect(0.5)
                        .frame(width: 34, height: 26)
                    HStack(spacing: 5) {
                        if store.isPrivate { Image(systemName: "lock") }
                        Text(verbatim: store.selectedConversation?.title ?? "New Chat")
                            .lineLimit(1)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(.primary.opacity(0.045), in: Capsule())
                    .overlay { Capsule().strokeBorder(.primary.opacity(0.07)) }
                }
                .frame(maxWidth: 210)
                .contentShape(Rectangle())
            }
            // Native borderless menus flatten the label to a title and one symbol.
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel(store.selectedConversation?.title ?? "New Chat")
            .accessibilityHint(store.isPrivate ? "Private conversation. Opens conversation actions." : "Opens conversation actions.")

            HStack(spacing: 13) {
                Button(action: toggleSidebar) {
                    Image(systemName: "sidebar.left").frame(width: 29, height: 27)
                }
                .accessibilityLabel(presentation.sidebarVisible ? "Hide sidebar" : "Show sidebar")
                .help(presentation.sidebarVisible ? "Hide sidebar" : "Show sidebar")
                if !presentation.sidebarVisible {
                    Button { navigate(.newChat) } label: { Image(systemName: "square.and.pencil").frame(width: 24, height: 27) }
                        .accessibilityLabel("New Chat")
                        .help("New Chat")
                        .keyboardShortcut("n", modifiers: .command)
                        .disabled(locked)
                }
                Spacer(minLength: 0)
                if let activeChat, activeChat.id == store.selectedID {
                    Button { jumpToEntry(session.activeEntryID) } label: {
                        Image(systemName: "scope").frame(width: 24, height: 27)
                    }
                    .accessibilityLabel("Jump to active task")
                    .help("Jump to active task")
                }
                if let openAssistant {
                    Button(action: openAssistant) { Image(systemName: "rectangle.topthird.inset.filled").frame(width: 24, height: 27) }
                        .accessibilityLabel("Open live command panel")
                        .help("Open live command panel")
                }
                optionsMenu
            }
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 18)
        .frame(height: 68)
    }

    private func toggleSidebar() {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
            presentation.sidebarVisible.toggle()
        }
    }

    private var optionsMenu: some View {
        Menu {
            Button("Task history", systemImage: "clock") { presentation.sheet = .history }
            Button("Saved receipts…", systemImage: "doc.text") { presentation.sheet = .receipts }
            Button("Diagnostics…", systemImage: "stethoscope") { presentation.sheet = .diagnostics }
            Button("Settings…", systemImage: "gear", action: showSettings)
            Divider()
            Button(store.isPrivate ? "Leave private mode…" : "Start private mode…", systemImage: "lock") {
                presentation.privacyConfirmation = true
            }
            .disabled(locked)
            Button("Clear saved conversations…", role: .destructive) { presentation.clearHistory = true }
                .disabled(store.isPrivate || (store.conversations.isEmpty && store.storageError == nil) || locked)
        } label: {
            Image(systemName: "ellipsis").frame(width: 24, height: 27)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Workspace options")
        .help("Workspace options")
    }

    private var composerArea: some View {
        WorkspaceComposer(session: session, store: store, draft: draft, voice: voice, presentation: presentation,
                          focused: $composerFocused, openSettings: showSettings, submitGoal: submitGoal,
                          openPip: { openAssistant?() })
            .id(session.contextRevision)
            .frame(maxWidth: WorkspaceColors.columnWidth)
            .padding(.horizontal, 22)
            .padding(.top, 10)
            .padding(.bottom, 15)
            .frame(maxWidth: .infinity)
            .background(WorkspaceColors.canvas(scheme))
    }

    private func submitGoal(destination: UUID? = nil) {
        guard !capturing, WorkspaceDraftGate.submit(session, destination: destination, openAssistant: openAssistant) else { return }
        presentation.voiceOpen = false
        jumpToEntry(session.activeEntryID)
    }

    private func stageDraft(_ text: String) {
        guard !locked else { return }
        draft.load(text)
        composerFocused = true
    }

    private func reuse(_ id: UUID, includeReply: Bool, followUp: Bool) {
        guard let text = store.reviewForReuse(entryID: id, includeReply: includeReply) else { return }
        stageDraft(followUp && !includeReply ? "Previous goal:\n" + text + "\n\nFollow-up: " : text)
    }

    private func resetComposerPresentation() {
        draft.pendingTranscript = nil
        presentation.voiceOpen = false
    }

    private func navigate(_ request: WorkspaceNavigation) {
        guard !locked else { return }
        if case .select(let chat, let entry) = request, chat == store.selectedID {
            jumpToEntry(entry)
        } else if hasDraft {
            presentation.navigation = request
            presentation.discardDraft = true
        } else {
            performNavigation(request)
        }
    }

    private func performNavigation(_ request: WorkspaceNavigation) {
        guard !locked else { return }
        switch request {
        case .newChat:
            _ = store.newConversation()
            composerFocused = true
        case .select(let chat, let entry):
            store.select(chat)
            if store.selectedID == chat { jumpToEntry(entry) }
        }
    }

    private func jumpToEntry(_ id: UUID?) {
        presentation.scrollEntry = id
        presentation.scrollRequest = UUID()
    }

    private func showRequestedHistory() {
        guard draft.history else { return }
        draft.history = false
        presentation.sheet = .history
    }

    private var stopActivity: (() -> Void)? {
        guard locked else { return nil }
        return { session.stopPipActivity(on: .workspace) }
    }

    private func showSettings() {
        openSettings?()
    }

    @ViewBuilder private func sheet(_ item: WorkspaceSheet) -> some View {
        switch item {
        case .prompts:
            RoutineLibraryView(draft: draft)
        case .claude:
            ClaudeExternalAgentView(liveSession: session, controller: session.claudeExternalAgent, draftGoal: draft.text)
        case .receipts:
            RunDetails()
        case .history:
            WorkspaceTaskHistory(store: store, navigationLocked: locked, stop: stopActivity,
                                 stopLabel: session.pipStopLabel) { chat, entry in
                presentation.sheet = nil
                // Wait until the sheet is dismissed before presenting a discard confirmation.
                presentation.historyDestination = .select(chat: chat, entry: entry)
            }
        case .browser:
            BrowserTaskView(session: session, isPrivate: store.isPrivate, busy: locked)
        case .diagnostics:
            CanopyDiagnosticsView(liveSession: session, shortcut: shortcut)
        case .model:
            WorkspaceSheetFrame(title: "Planner model") {
                PlannerModelPicker(session: session)
                    .padding(20).frame(minWidth: 340, alignment: .leading)
            }
        }
    }
}

private struct WorkspaceSheetFrame<Content: View>: View {
    let title: String
    @ViewBuilder var content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(title).font(.headline)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(14)
            Divider()
            content
        }
    }
}

struct WorkspaceStopButton: View {
    @ObservedObject var session: LiveSessionController

    var body: some View {
        Button(role: .destructive, action: { session.stopPipActivity(on: .workspace) }) {
            Image(systemName: "stop.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 31, height: 31)
                .background(WorkspaceColors.send, in: Circle())
                .contentShape(Circle())
        }
        .accessibilityLabel(session.pipStopLabel)
        .help(session.pipStopLabel)
        .keyboardShortcut(.cancelAction)
    }
}

private struct WorkspaceComposer: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var store: ConversationStore
    @ObservedObject var draft: GoalDraft
    @ObservedObject var voice: VoiceSession
    @ObservedObject var presentation: WorkspacePresentation
    var focused: FocusState<Bool>.Binding
    var openSettings: () -> Void
    var submitGoal: (UUID?) -> Void
    var openPip: () -> Void

    @AppStorage("canopy.integrationMode") private var integrationMode = BrainIntegrationMode.canopyUsesPlanner.rawValue
    @Environment(\.colorScheme) private var scheme

    private var capturing: Bool { voice.isActive }
    private var voiceAvailable: Bool { session.canRecord || capturing }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if session.modelSwitchOffer != nil {
                ModelSwitchReviewView(session: session)
            }
            if let transcript = draft.pendingTranscript {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Review transcript").font(.headline)
                    ScrollView {
                        Text(verbatim: transcript).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 90)
                    HStack {
                        Button("Replace draft") { useTranscript(transcript) }
                        Button("Keep draft") { draft.pendingTranscript = nil }
                    }
                }
            }
            if presentation.voiceOpen && voiceAvailable {
                ReviewedInput(choice: session.voiceChoice, voice: voice, beforeRecording: {
                    focused.wrappedValue = false
                    session.workspaceRecording = true
                },
                              canRecord: { session.canRecord }, keepTyping: { presentation.voiceOpen = false }, onCommand: stageTranscript)
                if !voice.status.isEmpty {
                    Text(verbatim: voice.status).font(.caption).foregroundStyle(.secondary)
                }
                Divider()
            }
            if !session.backgroundSchedule.steps.isEmpty {
                backgroundQueue
            }
            RestartRecoveryReview(session: session, openCommandPanel: openPip)
            if session.showsTaskSteps {
                ScrollView {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(session.taskSteps.indices.filter { !session.drivePause.reviewing || !session.taskSteps[$0].done }, id: \.self) { index in
                            let step = session.taskSteps[index]
                            HStack(alignment: .top) {
                                Image(systemName: step.done ? "checkmark.circle.fill" : "circle")
                                VStack(alignment: .leading) {
                                    Text(verbatim: step.request)
                                    if step.state == "sent" {
                                        Text("Sent, unverified").foregroundStyle(.orange)
                                    } else if step.state == "skipped" {
                                        Text("Skipped, no proof").foregroundStyle(.orange)
                                    }
                                    Text(verbatim: step.condition).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption).frame(maxHeight: 140)
            }
            if session.pausedTask != nil && session.progressInCurrentConversation {
                if session.showsPausedTaskReview {
                    PauseReview(session: session, includesSteps: false)
                    Button("Continue") { session.confirmPausedTask() }
                } else {
                    if let correction = session.pendingCorrection {
                        Text(verbatim: correction).font(.caption.bold())
                    }
                    Text("Paused for up to 30 minutes. Type “Actually, …” to change remaining steps or Resume to continue.")
                        .font(.caption)
                }
                Button("Stop task") {
                    session.stopTask(
                        stopTiming: .init(inputMs: ResponseTiming.currentUserInputEventMs(), surface: .workspace)
                    )
                }
            }
            if session.isRunning && session.activeEntryID == nil {
                Label(session.pendingApproval ?? "Canopy is working", systemImage: "circle.dotted")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !session.isRunning && !session.statusLine.isEmpty && session.statusLine != "Ready"
                && (session.activeEntryID == nil || store.selectedConversation?.entries.last?.status == .running) {
                if session.localMemoryDisplay != nil, session.taskState == .ended(.reply(session.statusLine)) {
                    ScrollView {
                        Text(verbatim: session.statusLine).font(.callout).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 140)
                    .scrollBounceBehavior(.basedOnSize)
                } else {
                    Text(verbatim: session.statusLine).font(.caption).foregroundStyle(.secondary)
                        .lineLimit(2).textSelection(.enabled)
                }
            }
            if capturing && !presentation.voiceOpen {
                Text(verbatim: voice.status).font(.caption).foregroundStyle(.secondary)
            }
            if !draft.notice.isEmpty {
                Text(verbatim: draft.notice).font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                addMenu
                TextField(session.isRunning ? "Pause, resume, or correct the task" : "Send a message",
                          text: draft.editorText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .lineLimit(1...5)
                    .padding(.vertical, 7)
                    .focused(focused)
                    .accessibilityLabel("Send a message")
                    .disabled(capturing)
                    .frame(maxWidth: .infinity, alignment: .leading)
                modePicker
                if session.pendingApproval != nil {
                    Button("Review", action: session.bringPendingReviewForward)
                        .buttonStyle(SubmitGoalStyle())
                        .frame(height: 31)
                        .help("Open the native approval window")
                } else {
                    Button {
                        presentation.voiceOpen.toggle()
                        if presentation.voiceOpen { focused.wrappedValue = false }
                    } label: {
                        Image(systemName: presentation.voiceOpen ? "mic.fill" : "mic")
                            .frame(width: 28, height: 31)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Voice input")
                    .help("Voice input")
                    .disabled(!voiceAvailable || capturing)
                }
                primaryAction
            }
            .padding(5)
            .padding(.leading, 4)
            .background(WorkspaceColors.composer(scheme), in: RoundedRectangle(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22).strokeBorder(.primary.opacity(0.09)).allowsHitTesting(false)
            }
        }
        .onChange(of: voice.isActive) { _, active in
            if !active { session.workspaceRecording = false }
        }
    }

    private var backgroundQueue: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Background queue").bold()
                Spacer()
                if session.backgroundSchedule.running {
                    Button("Stop queue") {
                        session.emergencyStop(
                            reason: "Background queue stopped",
                            stopTiming: .init(inputMs: ResponseTiming.currentUserInputEventMs(), surface: .workspace)
                        )
                    }
                } else {
                    Button("Clear") { session.backgroundSchedule = BackgroundSchedule() }
                    Button("Run in order") { session.runBackgroundQueue() }
                        .disabled(!session.canRecord || !draft.text.isEmpty || session.backgroundDestinations.isEmpty)
                }
            }
            Text("One change per app. Each must be verified before the next starts.")
                .foregroundStyle(.secondary)
            ForEach(session.backgroundSchedule.steps) { step in
                HStack {
                    Image(systemName: step.id == session.backgroundSchedule.current?.id ? "play.fill" : "circle")
                    Text(verbatim: step.target.bundle).bold()
                    Text(verbatim: step.repeatsEdit ? "Repeat verified edit" : step.goal)
                        .lineLimit(1).help(step.goal)
                }
            }
        }.font(.caption)
    }

    private var addMenu: some View {
        Menu {
            Button("Browser lookup…", systemImage: "safari") { presentation.sheet = .browser }
            Button("Saved prompts…", systemImage: "bookmark") { presentation.sheet = .prompts }
                .disabled(session.isRunning || session.liveEnabled || capturing)
            Button("Claude Code…", systemImage: "terminal") { presentation.sheet = .claude }
            if integrationMode == BrainIntegrationMode.canopyUsesPlanner.rawValue {
                Button("Planner model…", systemImage: "cpu") { presentation.sheet = .model }
            }
            if !session.backgroundDestinations.isEmpty {
                Menu("Run draft in background") {
                    ForEach(session.backgroundDestinations) { route in
                        Button(route.target.bundle + " · " + route.capabilities.sorted().joined(separator: ", ")) {
                            submitGoal(route.id)
                        }
                    }
                }.disabled(!session.canSubmitDraft || capturing || draft.followUpReview != nil)
            }
            if !session.queueDestinations.isEmpty {
                Menu("Queue draft in background") {
                    ForEach(session.queueDestinations) { route in
                        Button(route.target.bundle) { session.queueDraft(route.id) }
                    }
                }.disabled(!session.canSubmitDraft || capturing || draft.followUpReview != nil)
                if session.backgroundSchedule.steps.last?.literal != nil && draft.text.isEmpty {
                    Menu("Repeat verified text in…") {
                        ForEach(session.queueDestinations) { route in
                            Button(route.target.bundle) { session.queueDraft(route.id, repeatingEdit: true) }
                        }
                    }
                }
            }
            if session.canRequestUndo {
                Button("Request undo", systemImage: "arrow.uturn.backward", action: session.requestUndo)
            }
        } label: {
            Image(systemName: "plus").font(.system(size: 16, weight: .medium))
                .frame(width: 28, height: 31)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .accessibilityLabel("Add tools")
        .help("Browser lookup, saved prompts, and more")
    }

    private var modePicker: some View {
        Menu {
            Picker("Mode", selection: Binding(get: { session.chosenMode }, set: { session.chooseMode($0, openPip: openPip) })) {
                ForEach(PipMode.allCases, id: \.self) { Text($0.title).tag($0) }
            }
        } label: {
            HStack(spacing: 4) {
                Text(session.chosenMode.title)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .semibold))
            }
            .font(.callout.weight(.medium))
            .foregroundStyle(.primary.opacity(0.76))
            .padding(.horizontal, 8)
            .frame(height: 23)
            .background(.primary.opacity(0.055), in: Capsule())
            .frame(height: 31)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Mode")
        .accessibilityValue(session.chosenMode.title)
        .help(session.isRunning ? "Changing mode stops this task." : session.chosenMode == .guide ? "Pip shows you. It never clicks or types." : "Focus the intended window and open the command panel there.")
        .disabled(!session.canSwitchWorkspaceMode || capturing)
    }

    @ViewBuilder private var primaryAction: some View {
        let activity = session.isRunning || session.liveEnabled
        let submitsControl = activity && !capturing && session.correctionControlAvailable(draft.text)
        if submitsControl || (!activity && !capturing) {
            let enabled = session.canSubmitDraft && draft.pendingTranscript == nil
            let title = submitsControl ? "Submit task control" : "Start"
            Button(action: { submitGoal(nil) }) { actionCircle("arrow.up", enabled: enabled) }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!enabled)
                .accessibilityLabel(title)
                .help(title + " (⌘↩)")
        }
        if activity || capturing {
            WorkspaceStopButton(session: session).buttonStyle(.plain)
        }
    }

    private func actionCircle(_ symbol: String, enabled: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .frame(width: 31, height: 31)
            .background(enabled ? WorkspaceColors.send : Color.primary.opacity(0.09), in: Circle())
            .contentShape(Circle())
    }

    private func stageTranscript(_ text: String) {
        draft.reviewShortcut(text, take: voice.deliveringTake)
        if draft.pendingTranscript == nil { focusTranscript() }
    }

    private func useTranscript(_ text: String) {
        draft.loadTranscript(text)
        focusTranscript()
    }

    private func focusTranscript() {
        presentation.voiceOpen = false
        focused.wrappedValue = true
    }
}

enum WorkspaceColors {
    static let columnWidth: CGFloat = 660
    static let send = Color(red: 0.02, green: 0.42, blue: 0.60)

    static func canvas(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 15.0 / 255, green: 15.0 / 255, blue: 17.0 / 255)
                        : Color(red: 0.98, green: 0.98, blue: 0.985)
    }

    static func assistant(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 33.0 / 255, green: 33.0 / 255, blue: 35.0 / 255)
                        : Color(red: 0.92, green: 0.925, blue: 0.94)
    }

    static func user(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.06, green: 0.29, blue: 0.38)
                        : Color(red: 0.82, green: 0.91, blue: 0.97)
    }

    static func composer(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.15, green: 0.15, blue: 0.16) : .white
    }

    static func accent(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.39, green: 0.75, blue: 0.94) : send
    }
}
