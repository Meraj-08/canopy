import AppKit
import CanopyBrainClient
import CanopySpeech
import SwiftUI

@MainActor
final class HUDEditor: ObservableObject {
    @Published var voiceOpen = false
    @Published var showsRunDetails = false
    @Published var hovering = false
    @Published var hoveringPanel = false

    func showsHideButton(expanded: Bool) -> Bool {
        hovering || (!expanded && hoveringPanel)
    }

    func panelDidHide() {
        hovering = false
        hoveringPanel = false
        voiceOpen = false
        showsRunDetails = false
    }
}

/// The draft and reviewed voice session are shared with the Workspace.
struct CanopyHUD: View {
    @ObservedObject var liveSession: LiveSessionController
    @Binding var expanded: Bool
    let openWorkspace: () -> Void
    let openSetup: () -> Void
    let openSettings: () -> Void
    let hideAssistant: () -> Void
    let maximumExpandedSize: CGSize
    let openHistory: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage("canopy.driveConsent") private var driveConsent = false
    @AppStorage("canopy.holdToTalk") private var holdToTalk = false
    @FocusState private var fieldFocused: Bool
    @ObservedObject private var voice: VoiceSession
    @ObservedObject var editor: HUDEditor
    @ObservedObject private var draft: GoalDraft
    @ObservedObject private var appNotes: AppNotes
    private typealias ComposerPoseState = SwiftUI.State<HUDTransition.Pose>
    private typealias ComposerSizeState = SwiftUI.State<CGSize>
    @ComposerPoseState private var composerPose = .lowered
    @ComposerSizeState private var composerSize = .zero
    @StateObject private var appNotesEditor = AppNotesReviewEditor()

    init(liveSession: LiveSessionController, expanded: Binding<Bool>, openWorkspace: @escaping () -> Void,
         openSettings: @escaping () -> Void, editor: HUDEditor, hideAssistant: @escaping () -> Void,
         openSetup: @escaping () -> Void = {},
         maximumExpandedSize: CGSize = CGSize(width: 446, height: 600),
         openHistory: (() -> Void)? = nil) {
        self.liveSession = liveSession
        _expanded = expanded
        self.openWorkspace = openWorkspace
        self.openSetup = openSetup
        self.openSettings = openSettings
        self.editor = editor
        self.hideAssistant = hideAssistant
        self.maximumExpandedSize = maximumExpandedSize
        self.draft = liveSession.draft
        self.appNotes = liveSession.appNotes
        self.voice = liveSession.reviewedVoice
        self.openHistory = openHistory
    }

    /// The command panel's width, and no wider, so a voice caption or status wraps inside it.
    private var expandedColumnWidth: CGFloat {
        let designed = liveSession.taskView.state == .asking ? Theme.Size.approvalWidth : Theme.Size.panelWidth
        return min(designed, maximumExpandedSize.width)
    }

    private var capturingVoice: Bool {
        switch voice.activity {
        case .preparing, .listening, .transcribing: true
        default: false
        }
    }

    private var canStop: Bool { capturingVoice || liveSession.isRunning || liveSession.liveEnabled }
    private var compactActivity: Bool { !expanded && canStop && activity != nil }
    private var voiceAvailable: Bool { !liveSession.isRunning && !liveSession.liveEnabled }
    private var needsDriveConsent: Bool { liveSession.activeMode == .drive && !driveConsent }
    private var preview: Bool { liveSession.activeMode == .dryRun || liveSession.activeMode == .guide }
    private var submitTitle: String { preview ? "Preview goal" : "Run goal" }
    private var canSubmit: Bool {
        liveSession.canSubmitDraft && !capturingVoice && draft.pendingTranscript == nil &&
            (!needsDriveConsent || liveSession.reviewedWatchSubmission != nil)
    }

    private var sessionStatus: String? {
        if liveSession.companion.state == .stopped && phase == .reviewing {
            return liveSession.statusLine
        }
        guard !phase.hidesSessionDetails else { return nil }
        if voiceAvailable && (voice.activity == .blocked || voice.activity == .cancelled) { return nil }
        let status = liveSession.statusLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if phase == .waiting && status == "Waiting for your review" { return nil }
        guard !status.isEmpty, status != "Ready",
              status.trimmingCharacters(in: CharacterSet(charactersIn: ".…")) != activity?.title else { return nil }
        return status
    }

    private var liveMic: Bool { liveSession.micEnabled && liveSession.isLiveStreaming }

    private var phase: HUDActivity {
        HUDActivity.resolve(companion: liveSession.companion, running: liveSession.isRunning,
                            voice: voice.activity, hasSound: voice.hasSound,
                            reviewing: draft.pendingTranscript != nil || draft.reviewingVoice,
                            liveMic: liveMic, sharing: liveSession.screenCaptureEnabled,
                            requesting: liveSession.micEnabled && !liveMic,
                            reduceMotion: reduceMotion)
    }

    private var activity: (title: String, icon: String)? {
        guard phase != .idle else { return nil }
        let label = phase.label
        if liveMic && phase != .listening && phase != .microphone {
            return (label.title + " · Mic on", label.icon)
        }
        return label
    }

    private var voiceStatus: String? {
        guard voiceAvailable else { return nil }
        if capturingVoice { return expanded && voice.activity == .listening ? voice.status : nil }
        if voice.activity == .cancelled && voice.status == "Stopped." { return nil }
        if phase == .reviewing { return expanded ? "Review the transcript before submitting." : nil }
        return voice.activity == .readyForReview || voice.status.isEmpty ? nil : voice.status
    }

    var body: some View {
        FittedPanel(maxSize: maximumExpandedSize) { hudLayout }
        .task(id: ComposerMotionRequest(expanded: expanded, reduceMotion: reduceMotion)) {
            let direction: HUDTransition.Direction = expanded ? .reveal : .dismiss
            guard composerPose != direction.end else { return }
            _ = await HUDTransition(direction: direction, start: composerPose)
                .play(reduceMotion: { reduceMotion }) { composerPose = $0 }
        }
        .onHover { editor.hoveringPanel = $0 }
        .onAppear {
            updateAppNotesTarget()
            focusComposer()
        }
        .onDisappear { appNotesEditor.reset(); liveSession.pipWatch.dismiss() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { _ in
            liveSession.pipWatch.cancelPicker()
            appNotesEditor.reset()
            updateAppNotesTarget()
        }
        .onChange(of: appNotes.library) { _, _ in appNotesEditor.reset() }
        .onChange(of: draft.text) { _, _ in appNotesEditor.reset() }
        .onChange(of: canStop) { _, busy in
            if busy { liveSession.pipWatch.cancelPicker() }
            appNotesEditor.reset()
        }
        .onChange(of: liveSession.activeMode) { _, _ in appNotesEditor.reset() }
        .onChange(of: expanded) { _, expanded in
            if !expanded {
                appNotesEditor.reset()
                liveSession.pipWatch.cancelPicker()
                if liveSession.voiceDraftReview.stage == .editing { liveSession.discardVoiceDraft() }
            }
            focusComposer()
        }
        .onChange(of: voiceAvailable) { _, available in
            if !available && capturingVoice { voice.stop() }
        }
        .onChange(of: liveSession.activeEntryID) { _, _ in editor.showsRunDetails = false }
        .onChange(of: liveSession.contextRevision) { _, _ in
            appNotesEditor.reset()
            editor.voiceOpen = false
            editor.showsRunDetails = false
        }
    }

    private var hudLayout: some View {
        VStack(spacing: expanded ? 5 : 2) {
            cloudButton
                .contextMenu { Button("Open Setup…", action: openSetup) }
                .zIndex(compactActivity ? 1 : 0)
            if expanded {
                FittedPanel(maxSize: maximumExpandedSize) {
                    VStack(alignment: .leading, spacing: 5) {
                        WrittenHintPanel(session: liveSession, hints: liveSession.writtenHints)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let transcript = draft.pendingTranscript { transcriptReview(transcript) }
                        composer
                        watchPanel.frame(maxWidth: .infinity, alignment: .leading)
                        if let sessionStatus {
                            Text(sessionStatus)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxWidth: expandedColumnWidth, alignment: .leading)
                }
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { composerSize = $0 }
                .modifier(ComposerPresentation(pose: reduceMotion ? .rest : composerPose,
                                               height: composerSize.height))
            } else if showsComposerExit || showsCompactDetails {
                ZStack(alignment: .top) {
                    if showsComposerExit {
                        // Only the surface departs. Draft, review and voice controls
                        // leave the layout and accessibility tree on collapse.
                        let shape = RoundedRectangle(cornerRadius: 21)
                        shape.fill(LiveCommandPanel<EmptyView, EmptyView>.surface(
                            for: scheme, reduceTransparency: reduceTransparency))
                            .overlay { shape.strokeBorder(.primary.opacity(0.13)) }
                            .padding(.horizontal, 3)
                            .padding(.bottom, 4)
                            .frame(width: composerSize.width, height: composerSize.height)
                            .modifier(ComposerPresentation(pose: composerPose, height: composerSize.height))
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .padding(.top, 3)
                    }
                    if showsCompactDetails { compactDetails }
                }
            }
            if !expanded {
                watchPanel
                    .frame(maxWidth: 340)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .fixedSize()
    }

    private var showsComposerExit: Bool {
        !reduceMotion && composerPose.opacity > 0 && composerSize != .zero
    }

    private var showsCompactDetails: Bool {
        activity != nil || voiceStatus != nil || sessionStatus != nil
    }

    private var compactDetails: some View {
        VStack(spacing: 2) {
            if let activity, canStop {
                HStack(spacing: 1) {
                    Text(activity.title).font(.callout.weight(.medium))
                    Button(role: .destructive, action: stop) {
                        RoundedRectangle(cornerRadius: 1.2)
                            .fill(.black)
                            .frame(width: 6, height: 6)
                            .frame(width: 16, height: 16)
                            .background(.white, in: Circle())
                            .frame(width: 27, height: 27)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop")
                    .help("Stop the current activity")
                }
                .padding(.leading, 10)
                .padding(.trailing, 1)
                .padding(.vertical, 1)
                .background(.regularMaterial, in: Capsule())
                .overlay { Capsule().strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false) }
                // Pip's 60×45 canvas extends a little beyond the neutral 56×42 body.
                .padding(.top, phase.expression == .neutral ? -11 : -9)
            } else if let activity {
                pill {
                    Label(activity.title, systemImage: activity.icon)
                }
            }
            if let voiceStatus, voiceStatus != activity?.title {
                detailPill(voiceStatus, icon: voice.activity == .blocked ? "exclamationmark.circle" : "waveform")
            }
            if let sessionStatus {
                detailPill(sessionStatus, icon: nil)
            }
        }
    }

    private func updateAppNotesTarget() {
        let app = NSWorkspace.shared.frontmostApplication
        appNotesEditor.updateActiveBundle(app?.isActive == true ? app?.bundleIdentifier : nil)
    }

    private var cloudButton: some View {
        Button { expanded.toggle() } label: {
            CanopyHUDCloud(activity: phase, animatesPoses: true)
                .scaleEffect(editor.hovering && !reduceMotion ? 1.035 : 1)
                // Keep the overlapping lip decorative so Stop receives the entire press.
                .contentShape(CloudOutline().intersection(Rectangle().offset(x: 0, y: compactActivity ? -8 : 0)))
                .frame(width: 72, height: 57)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: editor.hovering)
        .accessibilityLabel(expanded ? "Collapse Canopy" : "Open Canopy")
        .accessibilityValue(phase == .microphone ? "Listening, sound detected" : activity?.title ?? "Ready")
        .help(expanded ? "Collapse Canopy" : "Open Canopy")
        .accessibilityAction(named: "Open Setup") { openSetup() }
        .accessibilityAction(named: "Hide Assistant", hide)
        .overlay(alignment: .topLeading) {
            if editor.showsHideButton(expanded: expanded) {
                hideButton
            }
        }
        .onHover { editor.hovering = $0 }
    }

    private var hideButton: some View {
        Button(action: hide) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
                .frame(width: 20, height: 20)
                .background(Color(white: 0.18).opacity(0.84), in: Circle())
                .overlay { Circle().strokeBorder(.white.opacity(0.23), lineWidth: 0.7) }
                .frame(width: 22, height: 22)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Hide Assistant")
        .accessibilityHint("Stops current activity. Reopen Canopy with the shortcut or Dock icon.")
        .help("Hide Assistant and stop current activity")
        .padding(.leading, 5)
    }

    private func hide() {
        voice.reset()
        hideAssistant()
    }

    private var watchPanel: some View {
        PipWatchPanel(current: { [weak liveSession] in liveSession?.pipWatchTarget() },
                      allowed: { [weak liveSession] in liveSession?.conversations.isPrivate == false },
                      watch: liveSession.pipWatch)
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !canStop {
                AppNotesReviewView(session: liveSession, notes: appNotes,
                                   conversations: liveSession.conversations, draft: draft, editor: appNotesEditor)
            }
            if !draft.notice.isEmpty {
                Text(verbatim: draft.notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !holdToTalk {
                ReviewedInput(choice: liveSession.voiceChoice, voice: voice, beforeRecording: {
                    fieldFocused = false
                    liveSession.workspaceRecording = false
                }, canRecord: { liveSession.canRecord }, keepTyping: {}, onCommand: { text in
                    liveSession.draft.reviewShortcut(text)
                })
            }
            if liveSession.voiceDraftReview.stage == .available {
                Button("Review voice suggestion") {
                    if liveSession.revealVoiceDraft() { focusComposer() }
                }
                .buttonStyle(.link)
            }
            if liveSession.voiceDraftReview.stage == .editing {
                Text("Check the suggested command before submitting.")
                    .font(.caption)
                    .foregroundStyle(Color.commandDetail(scheme))
                Button("Discard", action: liveSession.discardVoiceDraft)
                    .buttonStyle(.link)
            }
            ConnectedCommandPanel(
                session: liveSession,
                openPip: { expanded = true },
                openHistory: { handoffToWorkspace(showHistory: true) },
                openSettings: openSettings,
                hidePip: hide,
                closePanel: { expanded = false },
                availableWidth: maximumExpandedSize.width
            )
        }
    }

    private var messageControls: some View {
        HStack(spacing: 4) {
            optionsMenu
            TextField("Message Canopy", text: $draft.text,
                      prompt: Text("Message Canopy").foregroundColor(.commandDetail(scheme)), axis: .vertical)
                .id(liveSession.contextRevision)
                .textFieldStyle(.plain)
                .font(.body)
                .lineLimit(1...3)
                .focused($fieldFocused)
                .accessibilityLabel("Describe a goal")
                .frame(minWidth: 38, maxWidth: .infinity)
            modeMenu
            iconButton("Voice input", icon: "mic", selected: editor.voiceOpen) {
                fieldFocused = false
                editor.voiceOpen.toggle()
            }
            .disabled(!liveSession.canRecord)
            workspaceButton
            Button(action: submit) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(CommandSendStyle())
            .keyboardShortcut(.defaultAction)
            .disabled(!canSubmit)
            .accessibilityLabel(submitTitle)
            .help(submitHelp)
        }
    }

    private var activeControls: some View {
        HStack(spacing: 8) {
            if capturingVoice || editor.voiceOpen {
                Image(systemName: "mic").accessibilityHidden(true)
                    .foregroundStyle(Color.commandDetail(scheme))
            }
            optionsMenu
            workspaceButton
            if liveSession.voiceDraftReview.stage != .editing && (liveSession.waitingForLessonClick || liveSession.lessonPaused) {
                Button(liveSession.lessonPaused ? "Resume" : "Pause") { liveSession.toggleLessonPause() }
                    .help(liveSession.lessonPaused ? "Resume this lesson in the same window" : "Pause this lesson")
            }
            if liveSession.voiceDraftReview.stage == .editing {
                TextField("Voice suggestion", text: $draft.text)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .accessibilityLabel("Edit voice suggestion")
                Button("Discard", action: liveSession.discardVoiceDraft)
                Button(submitTitle, action: submit)
                    .buttonStyle(SubmitGoalStyle())
                    .disabled(!canSubmit)
            } else if liveSession.canHandoffLesson {
                TextField("Actually, you do it", text: $draft.text)
                    .textFieldStyle(.plain)
                    .focused($fieldFocused)
                    .accessibilityLabel("Type Actually, you do it and press Return to request handoff")
                    .onSubmit {
                        if liveSession.canHandoffLesson { submit() }
                    }
                Button("You do it") { liveSession.requestLessonHandoff() }
                    .buttonStyle(SubmitGoalStyle())
                    .help("Ask Pip to take over from this step")
            } else {
                Spacer(minLength: 0)
            }
            if liveSession.pendingApproval != nil {
                Button("Review") {
                    expanded = false
                    liveSession.bringPendingReviewForward()
                }
                .buttonStyle(SubmitGoalStyle())
                .help("Open the native approval window")
            }
            stopButton
        }
    }

    private var workspaceButton: some View {
        iconButton("Open Workspace", icon: "macwindow") { handoffToWorkspace() }
    }

    private var optionsMenu: some View {
        Menu {
            Button("Watch progress…") {
                liveSession.pipWatch.prepare(liveSession.pipWatchTarget())
            }
            .disabled(canStop || liveSession.activeMode == .dryRun)
            Button("Task History") { handoffToWorkspace(showHistory: true) }
            if liveSession.activeEntryID != nil || editor.showsRunDetails {
                Button(editor.showsRunDetails ? "Hide task details" : "Show task details") {
                    editor.showsRunDetails.toggle()
                }
            }
            if liveSession.canRequestUndo {
                Button("Request Undo") {
                    expanded = false
                    fieldFocused = false
                    liveSession.requestUndo()
                }
            }
            Button("Routing & Settings…", action: openSettings)
            Button("Setup…", action: openSetup)
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 23, height: 27)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Canopy options")
        .help("Canopy options")
    }

    private var modeTitle: String {
        switch liveSession.activeMode {
        case .dryRun: "Preview"
        case .guide: "Guide"
        case .background: "Background"
        case .drive: "Drive"
        }
    }

    private var submitHelp: String {
        if preview { return "\(modeTitle) · No desktop edits" }
        return "Bring the intended app forward before running"
    }

    private var modeMenu: some View {
        Menu {
            Picker("Mode", selection: Binding(
                get: { liveSession.activeMode },
                set: { liveSession.selectMode($0) }
            )) {
                Text("Preview").tag(BrainExecutionMode.dryRun)
                Text("Guide").tag(BrainExecutionMode.guide)
                Text("Background · Act in target").tag(BrainExecutionMode.background)
                Text("Drive · Allow focus changes").tag(BrainExecutionMode.drive)
            }
        } label: {
            Text(modeTitle)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.commandDetail(scheme))
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(.primary.opacity(0.06), in: Capsule())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Mode")
        .accessibilityValue(modeTitle)
        .help(submitHelp)
    }

    private func handoffToWorkspace(showHistory: Bool = false) {
        if capturingVoice { voice.stop() }
        expanded = false
        if showHistory, let openHistory {
            openHistory()
        } else {
            if showHistory { draft.history = true }
            openWorkspace()
        }
    }

    private func transcriptReview(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Transcript").font(.caption.weight(.semibold))
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            HStack {
                Button("Use transcript") {
                    draft.text = text
                    draft.pendingTranscript = nil
                    draft.reviewingVoice = true
                    editor.voiceOpen = false
                    focusComposer()
                }
                Button("Discard transcript") { draft.pendingTranscript = nil }
            }
        }
    }

    private func pill<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 6, content: content)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.regularMaterial, in: Capsule())
            .overlay { Capsule().strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false) }
    }

    private func detailPill(_ text: String, icon: String?) -> some View {
        Button { expanded = true } label: {
            pill {
                if let icon { Image(systemName: icon).accessibilityHidden(true) }
                Text(text).lineLimit(1).frame(maxWidth: 290)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help("Open Canopy to read the full message")
        .accessibilityHint("Open Canopy to read the full message")
    }

    private func stop() {
        if capturingVoice { voice.stop() }
        if liveSession.isRunning || liveSession.liveEnabled { liveSession.emergencyStop(reason: "Stopped") }
    }

    private var stopButton: some View {
        Button(role: .destructive, action: stop) {
            Label("Stop", systemImage: "stop.fill").font(.caption.weight(.semibold))
                .foregroundStyle(scheme == .dark ? Color.white : Color.black)
        }
        .buttonStyle(.bordered)
        .help("Stop the current activity")
    }

    private func iconButton(_ title: String, icon: String, selected: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .medium))
                .frame(width: 28, height: 27)
                .background(Color.primary.opacity(selected ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 7))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(title)
    }

    private func focusComposer() {
        fieldFocused = expanded && !capturingVoice && (!liveSession.isRunning || liveSession.canHandoffLesson)
    }

    private func reviewTranscript(_ text: String) {
        if draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            draft.text = text
            draft.reviewingVoice = true
            editor.voiceOpen = false
        } else {
            draft.pendingTranscript = text
        }
    }

    private func submit() {
        guard canSubmit, draft.readyToSubmit(isPrivate: liveSession.conversations.isPrivate) else { return }
        let watchSubmission = liveSession.reviewedWatchSubmission
        if watchSubmission == nil || watchSubmission?.isStop == true {
            expanded = false
            fieldFocused = false
        }
        // Once explicitly submitted, show the command result even if admission fails.
        draft.reviewingVoice = false
        voice.reset()
        if liveSession.submitDraft() {
            editor.voiceOpen = false
        } else {
            expanded = true
            focusComposer()
        }
    }
}


private struct ComposerMotionRequest: Equatable {
    let expanded: Bool
    let reduceMotion: Bool
}

/// Reports at most the space the assistant window has, so a long reply cannot grow past it.
private struct FittedPanel: Layout {
    var maxSize: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let fitted = view.sizeThatFits(ProposedViewSize(width: maxSize.width, height: nil))
        return CGSize(width: min(fitted.width, maxSize.width), height: min(fitted.height, maxSize.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let view = subviews.first else { return }
        view.place(at: bounds.origin, anchor: .topLeading,
                   proposal: ProposedViewSize(width: bounds.width, height: bounds.height))
    }
}

private struct ComposerPresentation: ViewModifier {
    let pose: HUDTransition.Pose
    let height: CGFloat

    func body(content: Content) -> some View {
        let scale = min(1, pose.scale)
        // The scaled card stays inside its original layout bounds.
        let space = height * (1 - scale)
        content.scaleEffect(scale, anchor: .top)
            .offset(y: min(max(0, pose.offset), 24, space * 0.9))
            .opacity(pose.opacity)
    }
}
