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
    @Published var text = ""
    @Published var notice = ""

    @Published var pendingTranscript: String?
    @Published var reviewingVoice = false

    func resetVoiceReview() {
        pendingTranscript = nil
        reviewingVoice = false
    }

    func load(_ source: String) {
        reviewingVoice = false
        text = source
        notice = "Review the goal and mode before submitting. Nothing has been sent."
    }

    func openURL(_: URL) {
        // Even if Launch Services delivers a stale registration, never interpret
        // the URL as a command, a prompt, a mode change or a window identifier.
        notice = "Canopy doesn’t accept commands from links."
    }
}

struct WorkspaceView: View {
    @ObservedObject var liveSession: LiveSessionController
    var openAssistant: (() -> Void)? = nil
    var openSettings: (() -> Void)? = nil

    var body: some View {
        ConversationWorkspace(session: liveSession, store: liveSession.conversations, draft: liveSession.draft, voice: liveSession.reviewedVoice,
                              openAssistant: openAssistant, openSettings: openSettings)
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
    case prompts, claude, history, receipts, browser, diagnostics, settings, model
    var id: Self { self }
}

private struct ConversationWorkspace: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var store: ConversationStore
    @ObservedObject var draft: GoalDraft
    @ObservedObject var voice: VoiceSession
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
                WorkspaceTranscript(session: session, conversation: store.selectedConversation,
                                    scrollRequest: presentation.scrollRequest, scrollEntry: presentation.scrollEntry,
                                    stageDraft: stageDraft,
                                    reuse: reuse,
                                    openDiagnostics: { presentation.sheet = .diagnostics })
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
                VStack(spacing: 2) {
                    CanopyHUDCloud(activity: .idle)
                        .scaleEffect(0.62)
                        .frame(width: 46, height: 34)
                    HStack(spacing: 5) {
                        if store.isPrivate { Image(systemName: "lock") }
                        Text(verbatim: store.selectedConversation?.title ?? "New Chat")
                            .lineLimit(1)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 13, weight: .semibold))
                }
                .frame(maxWidth: 220)
            }
            .menuStyle(.borderlessButton)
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
                          focused: $composerFocused, openSettings: showSettings, submitGoal: submitGoal)
            .id(session.contextRevision)
            .frame(maxWidth: WorkspaceColors.columnWidth)
            .padding(.horizontal, 22)
            .padding(.top, 10)
            .padding(.bottom, 15)
            .frame(maxWidth: .infinity)
            .background(WorkspaceColors.canvas(scheme))
    }

    private func submitGoal() {
        guard session.canSubmitDraft, !capturing, draft.pendingTranscript == nil else { return }
        if session.submitDraft() {
            presentation.voiceOpen = false
            jumpToEntry(session.activeEntryID)
        }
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
        return {
            if capturing { voice.stop() }
            if session.isRunning || session.liveEnabled { session.emergencyStop(reason: "Stopped") }
        }
    }

    private func showSettings() {
        if let openSettings { openSettings() } else { presentation.sheet = .settings }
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
            WorkspaceTaskHistory(store: store, navigationLocked: locked, stop: stopActivity) { chat, entry in
                presentation.sheet = nil
                // Wait until the sheet is dismissed before presenting a discard confirmation.
                presentation.historyDestination = .select(chat: chat, entry: entry)
            }
        case .browser:
            BrowserTaskView()
        case .diagnostics:
            CanopyDiagnosticsView(liveSession: session)
        case .model:
            WorkspaceSheetFrame(title: "Planner model") {
                PlannerModelPicker(session: session)
                    .padding(20).frame(minWidth: 340, alignment: .leading)
            }
        case .settings:
            WorkspaceSheetFrame(title: "Settings") { CanopySettingsView(liveSession: session) }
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

private struct WorkspaceComposer: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var store: ConversationStore
    @ObservedObject var draft: GoalDraft
    @ObservedObject var voice: VoiceSession
    @ObservedObject var presentation: WorkspacePresentation
    var focused: FocusState<Bool>.Binding
    var openSettings: () -> Void
    var submitGoal: () -> Void

    @AppStorage("canopy.driveConsent") private var driveConsent = false
    @AppStorage("canopy.integrationMode") private var integrationMode = BrainIntegrationMode.canopyUsesPlanner.rawValue
    @Environment(\.colorScheme) private var scheme

    private var capturing: Bool { voice.isActive }
    private var voiceAvailable: Bool { session.canRecord || capturing }
    private var preview: Bool { session.activeMode == .dryRun || session.activeMode == .guide }
    private var needsDriveConsent: Bool { session.activeMode == .drive && !driveConsent }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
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
                VoiceControls(session: voice, beforeRecording: {
                    focused.wrappedValue = false
                    session.workspaceRecording = true
                },
                              canRecord: { session.canRecord }, onCommand: stageTranscript)
                if !voice.status.isEmpty {
                    Text(verbatim: voice.status).font(.caption).foregroundStyle(.secondary)
                }
                Divider()
            }
            if session.isRunning && session.activeEntryID == nil {
                Label("Canopy is working", systemImage: "circle.dotted")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let approval = session.pendingApproval {
                HStack {
                    Label(approval, systemImage: "checkmark.shield").foregroundStyle(.orange)
                    Spacer()
                    Button("Show review", action: session.bringPendingReviewForward)
                }.font(.caption)
            }
            if !session.isRunning && !session.statusLine.isEmpty && session.statusLine != "Ready"
                && (session.activeEntryID == nil || store.selectedConversation?.entries.last?.status == .running) {
                Text(verbatim: session.statusLine).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2).textSelection(.enabled)
            }
            if capturing && !presentation.voiceOpen {
                Text(verbatim: voice.status).font(.caption).foregroundStyle(.secondary)
            }
            if !draft.notice.isEmpty {
                Text(verbatim: draft.notice).font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .bottom, spacing: 8) {
                addMenu
                TextField("Send a message", text: $draft.text, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .lineLimit(1...5)
                    .padding(.vertical, 7)
                    .focused(focused)
                    .accessibilityLabel("Send a message")
                    .disabled(session.isRunning || capturing)
                    .frame(maxWidth: .infinity, alignment: .leading)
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
                primaryAction
            }
            .padding(5)
            .padding(.leading, 4)
            .background(WorkspaceColors.composer(scheme), in: RoundedRectangle(cornerRadius: 22))
            .overlay {
                RoundedRectangle(cornerRadius: 22).strokeBorder(.primary.opacity(0.09)).allowsHitTesting(false)
            }
            HStack(spacing: 7) {
                modePicker
                if session.activeMode != .dryRun && !session.isRunning {
                    Text("For a desktop target, focus its window and open the command panel there.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 9)
            if needsDriveConsent {
                Button("Enable Drive in Settings…", action: openSettings).font(.caption)
            }
        }
        .onChange(of: voice.isActive) { _, active in
            if !active { session.workspaceRecording = false }
        }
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
            if session.canRequestUndo {
                Button("Request undo", systemImage: "arrow.uturn.backward", action: session.requestUndo)
            }
        } label: {
            Image(systemName: "plus").font(.system(size: 16, weight: .medium))
                .frame(width: 28, height: 31)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Add tools")
        .help("Browser lookup, saved prompts, and more")
    }

    private var modePicker: some View {
        Picker("Mode", selection: Binding(get: { session.activeMode }, set: session.selectMode)) {
            Text("Dry run").tag(BrainExecutionMode.dryRun)
            Text("Guide").tag(BrainExecutionMode.guide)
            Text("Background").tag(BrainExecutionMode.background)
            Text("Drive").tag(BrainExecutionMode.drive)
        }
        .labelsHidden()
        .pickerStyle(.menu)
        .buttonStyle(.borderless)
        .controlSize(.small)
        .fixedSize()
        .accessibilityLabel("Mode")
        .disabled(session.isRunning || session.liveEnabled || capturing)
    }

    @ViewBuilder private var primaryAction: some View {
        if capturing || session.isRunning || session.liveEnabled {
            Button(role: .destructive) {
                if capturing { voice.stop() }
                if session.isRunning || session.liveEnabled { session.emergencyStop(reason: "Stopped") }
            } label: { actionCircle("stop.fill", enabled: true) }
            .buttonStyle(.plain)
            .accessibilityLabel("Stop")
            .help("Stop current activity")
            .keyboardShortcut(.cancelAction)
        } else {
            let enabled = session.canSubmitDraft && draft.pendingTranscript == nil && !needsDriveConsent
            let title = preview ? "Preview goal" : "Run goal"
            Button(action: submitGoal) { actionCircle("arrow.up", enabled: enabled) }
                .buttonStyle(.plain)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!enabled)
                .accessibilityLabel(title)
                .help(title + " (⌘↩)")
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
        if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            useTranscript(text)
        } else {
            draft.pendingTranscript = text
        }
    }

    private func useTranscript(_ text: String) {
        draft.load(text)
        draft.pendingTranscript = nil
        draft.reviewingVoice = true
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
