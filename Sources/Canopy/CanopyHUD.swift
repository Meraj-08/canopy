import AppKit
import CanopyBrainClient
import CanopySpeech
import SwiftUI

@MainActor
final class HUDEditor: ObservableObject {
    @Published var voiceOpen = false
    @Published var hovering = false
    @Published var hoveringPanel = false
    @Published var arrived = false
    @Published var composerVisible = false

    func showsHideButton(expanded: Bool) -> Bool {
        hovering || (!expanded && hoveringPanel)
    }

    func panelDidHide() {
        hovering = false
        hoveringPanel = false
        arrived = false
        composerVisible = false
        voiceOpen = false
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
    @AppStorage("canopy.driveConsent") private var driveConsent = false
    @FocusState private var fieldFocused: Bool
    @ObservedObject private var voice: VoiceSession
    @ObservedObject var editor: HUDEditor
    @ObservedObject private var draft: GoalDraft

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
        self.voice = liveSession.reviewedVoice
        self.openHistory = openHistory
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
        liveSession.canSubmitDraft && !capturingVoice && draft.pendingTranscript == nil && !needsDriveConsent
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
        VStack(spacing: expanded ? 5 : 2) {
            cloudButton
                .contextMenu { Button("Open Setup…", action: openSetup) }
                .zIndex(compactActivity ? 1 : 0)
                .offset(y: reduceMotion || editor.arrived ? 0 : 3)
                .opacity(reduceMotion || editor.arrived ? 1 : 0.15)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.19), value: editor.arrived)
            if expanded {
                composer
                    .scaleEffect(reduceMotion || editor.composerVisible ? 1 : 0.96, anchor: .top)
                    .opacity(reduceMotion || editor.composerVisible ? 1 : 0.6)
                    .onAppear {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            editor.composerVisible = true
                        }
                    }
                    .onDisappear { editor.composerVisible = false }
            } else {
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
        .fixedSize()
        .onHover { editor.hoveringPanel = $0 }
        .onAppear {
            editor.arrived = true
            focusComposer()
        }
        .onChange(of: expanded) { _, _ in focusComposer() }
        .onChange(of: voiceAvailable) { _, available in
            if !available && capturingVoice { voice.stop() }
        }
        .onChange(of: liveSession.contextRevision) { _, _ in editor.voiceOpen = false }
    }

    private var cloudButton: some View {
        Button { expanded.toggle() } label: {
            CanopyHUDCloud(activity: phase)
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

    private var composer: some View {
        LiveCommandPanel(maximumHUDSize: maximumExpandedSize) {
            header
            VStack(alignment: .leading, spacing: 8) {
                modePicker
                if liveSession.isRunning {
                    if let request = liveSession.activeRequest {
                        Text(verbatim: request)
                            .font(.body.weight(.medium))
                            .lineLimit(2)
                            .textSelection(.enabled)
                            .accessibilityLabel("Current request")
                            .accessibilityValue(request)
                    }
                } else {
                    TextField("Describe a goal", text: $draft.text, axis: .vertical)
                        .id(liveSession.contextRevision)
                        .textFieldStyle(.plain)
                        .font(.body)
                        .lineLimit(1...4)
                        .focused($fieldFocused)
                        .disabled(liveSession.isRunning || capturingVoice)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityLabel("Describe a goal")
                }
                if !draft.notice.isEmpty {
                    Text(draft.notice).font(.caption).foregroundStyle(.secondary)
                }
                if !liveSession.isRunning && liveSession.targetBundle == nil && liveSession.activeMode != .dryRun {
                    Text("Switch to the target app, then click Pip or use the shortcut.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if needsDriveConsent {
                    Button("Enable Drive in Settings", action: openSettings)
                        .buttonStyle(.link)
                        .font(.caption)
                }
                if voiceAvailable && (editor.voiceOpen || capturingVoice) {
                    VoiceControls(
                        session: voice,
                        beforeRecording: {
                            liveSession.workspaceRecording = false
                            fieldFocused = false
                        },
                        canRecord: { liveSession.canRecord },
                        onCommand: reviewTranscript
                    )
                }
                if let transcript = draft.pendingTranscript {
                    transcriptReview(transcript)
                }
            }
            if let voiceStatus {
                Text(voiceStatus).font(.caption).foregroundStyle(.secondary)
            }
            LiveCommandTimeline(
                store: liveSession.conversations,
                entryID: liveSession.activeEntryID,
                activity: activity,
                detail: sessionStatus,
                pendingReview: liveSession.pendingApproval,
                openReview: {
                    expanded = false
                    liveSession.bringPendingReviewForward()
                }
            )
        } actions: {
            HStack(spacing: 8) {
                iconButton("Voice input", icon: "mic", selected: editor.voiceOpen || capturingVoice) {
                    fieldFocused = false
                    editor.voiceOpen.toggle()
                }
                .disabled(!liveSession.canRecord || capturingVoice)
                if liveSession.canRequestUndo {
                    iconButton("Request undo", icon: "arrow.uturn.backward") {
                        expanded = false
                        fieldFocused = false
                        liveSession.requestUndo()
                    }
                }
                Spacer(minLength: 4)
                if canStop {
                    stopButton
                } else {
                    Button(submitTitle, action: submit)
                        .buttonStyle(SubmitGoalStyle())
                        .keyboardShortcut(.defaultAction)
                        .disabled(!canSubmit)
                }
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Command").font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Label(targetLabel, systemImage: "scope")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityLabel("Target")
                    .accessibilityValue(targetLabel)
                    .help(liveSession.targetBundle ?? targetLabel)
            }
            Spacer(minLength: 4)
            iconButton("Open Workspace", icon: "macwindow") { handoffToWorkspace() }
            Menu {
                Button("Task History") { handoffToWorkspace(showHistory: true) }
                Button("Settings…", action: openSettings)
                Button("Setup…", action: openSetup)
            } label: {
                Image(systemName: "ellipsis.circle").font(.system(size: 14, weight: .medium))
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Canopy options")
        }
    }

    private var targetLabel: String {
        guard let bundle = liveSession.targetBundle else { return "No desktop target" }
        return ConversationEntry.targetName(bundle)
    }

    private var modePicker: some View {
        HStack(spacing: 8) {
            Picker("Mode", selection: Binding(
                get: { liveSession.activeMode },
                set: { liveSession.selectMode($0) }
            )) {
                Text("Dry run").tag(BrainExecutionMode.dryRun)
                Text("Guide").tag(BrainExecutionMode.guide)
                Text("Background").tag(BrainExecutionMode.background)
                Text("Drive").tag(BrainExecutionMode.drive)
            }
            .fixedSize()
            .disabled(liveSession.isRunning || liveSession.liveEnabled || capturingVoice)
            if liveSession.usesDemoPlanner {
                Text("Demo planner").font(.caption).foregroundStyle(.secondary)
            }
        }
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
        fieldFocused = expanded && !capturingVoice && !liveSession.isRunning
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
        guard canSubmit else { return }
        expanded = false
        fieldFocused = false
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
