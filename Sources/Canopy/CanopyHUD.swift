import CanopyBrainClient
import CanopySpeech
import SwiftUI

@MainActor
final class HUDEditor: ObservableObject {
    @Published var draft = ""
    @Published var transcript: String?
    @Published var reviewingVoice = false
    @Published var voiceOpen = false
    @Published var optionsOpen = false
    @Published var hovering = false
    @Published var hoveringPanel = false
    @Published var arrived = false
    @Published var composerVisible = false

    func showsHideButton(expanded: Bool) -> Bool {
        hovering || (!expanded && hoveringPanel)
    }

    // Keep unsent text and transcript review in memory across a panel remount.
    func panelDidHide() {
        hovering = false
        hoveringPanel = false
        arrived = false
        composerVisible = false
        voiceOpen = false
        optionsOpen = false
    }
}

/// The panel owns the draft. Recording belongs to this mounted HUD only.
struct CanopyHUD: View {
    @ObservedObject var liveSession: LiveSessionController
    @Binding var expanded: Bool
    let openWorkspace: () -> Void
    let openSetup: () -> Void
    let openSettings: () -> Void
    let hideAssistant: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("canopy.driveConsent") private var driveConsent = false
    @FocusState private var fieldFocused: Bool
    @StateObject private var voice = VoiceSession()
    @ObservedObject var editor: HUDEditor

    init(liveSession: LiveSessionController, expanded: Binding<Bool>, openWorkspace: @escaping () -> Void,
         openSettings: @escaping () -> Void, editor: HUDEditor, hideAssistant: @escaping () -> Void,
         openSetup: @escaping () -> Void = {}) {
        self.liveSession = liveSession
        _expanded = expanded
        self.openWorkspace = openWorkspace
        self.openSetup = openSetup
        self.openSettings = openSettings
        self.editor = editor
        self.hideAssistant = hideAssistant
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
        !liveSession.isRunning && !capturingVoice && editor.transcript == nil && !needsDriveConsent
            && !editor.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canRequestUndo: Bool {
        !canStop && liveSession.connectionState == .connected
            && (liveSession.activeMode == .drive || liveSession.activeMode == .background)
            && liveSession.verifiedActions.contains { $0.action == "move_window" || $0.action == "maximize" }
    }

    private var sessionStatus: String? {
        if liveSession.companion.state == .stopped && phase == .reviewing {
            return liveSession.statusLine
        }
        guard !phase.hidesSessionDetails else { return nil }
        if voiceAvailable && (voice.activity == .blocked || voice.activity == .cancelled) { return nil }
        let status = liveSession.statusLine.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !status.isEmpty, status != "Ready",
              status.trimmingCharacters(in: CharacterSet(charactersIn: ".…")) != activity?.title else { return nil }
        return status
    }

    private var liveMic: Bool { liveSession.micEnabled && liveSession.isLiveStreaming }

    private var phase: HUDActivity {
        HUDActivity.resolve(companion: liveSession.companion, running: liveSession.isRunning,
                            voice: voice.activity, hasSound: voice.hasSound,
                            reviewing: editor.transcript != nil || editor.reviewingVoice,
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
        .onDisappear { voice.reset() }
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
        .accessibilityAction(named: "Open Setup", openSetup)
        .accessibilityAction(named: "Hide Assistant", hide)
        .overlay(alignment: .topLeading) {
            if editor.showsHideButton(expanded: expanded) {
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
        }
        .onHover { editor.hovering = $0 }
    }

    private func hide() {
        voice.reset()
        hideAssistant()
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("Describe a goal", text: $editor.draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15))
                    .lineLimit(1...3)
                    .padding(.vertical, 7)
                    .focused($fieldFocused)
                    .disabled(liveSession.isRunning || capturingVoice)
                    .accessibilityLabel("Describe a goal")
                iconButton("Voice input", icon: "mic", selected: editor.voiceOpen || capturingVoice) {
                    fieldFocused = false
                    editor.voiceOpen.toggle()
                }
                .disabled(!voiceAvailable || capturingVoice)
                Button(submitTitle, action: submit)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
                    .help("Send the goal to your configured agent in the selected mode")
            }
            .padding(.leading, 9)
            .padding(.trailing, 4)
            .padding(.vertical, 3)
            .background(.primary.opacity(0.055), in: RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 6) {
                Picker("Mode", selection: Binding(
                    get: { liveSession.activeMode },
                    set: { liveSession.selectMode($0) }
                )) {
                    Text("Dry run").tag(BrainExecutionMode.dryRun)
                    Text("Guide").tag(BrainExecutionMode.guide)
                    Text("Background").tag(BrainExecutionMode.background)
                    Text("Drive").tag(BrainExecutionMode.drive)
                }
                .labelsHidden()
                .accessibilityLabel("Mode")
                .fixedSize()
                .disabled(liveSession.isRunning || liveSession.liveEnabled || capturingVoice)
                if liveSession.usesDemoPlanner {
                    Text("Demo planner").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if canStop { stopButton }
                if canRequestUndo {
                    iconButton("Request undo", icon: "arrow.uturn.backward") {
                        expanded = false
                        fieldFocused = false
                        liveSession.requestUndo()
                    }
                }
                iconButton("Canopy options", icon: "ellipsis", selected: editor.optionsOpen) { editor.optionsOpen.toggle() }
                iconButton("Open Workspace", icon: "macwindow") {
                    if capturingVoice { voice.stop() }
                    expanded = false
                    openWorkspace()
                }
                iconButton("Collapse Canopy", icon: "chevron.up") { expanded = false }
            }
            if editor.optionsOpen || needsDriveConsent {
                options
            }
            if voiceAvailable && (editor.voiceOpen || capturingVoice) {
                Divider()
                VoiceControls(session: voice, beforeRecording: { fieldFocused = false }, onCommand: reviewTranscript)
            }
            if let transcript = editor.transcript {
                transcriptReview(transcript)
            }
            if activity != nil || voiceStatus != nil || sessionStatus != nil {
                statusDetails
            }
        }
        .padding(12)
        .frame(width: 440)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 17))
        .overlay {
            RoundedRectangle(cornerRadius: 17)
                .strokeBorder(.primary.opacity(0.12))
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 3)
        .padding(.bottom, 4)
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            HStack(spacing: 8) {
                if editor.optionsOpen { PlannerModelPicker(session: liveSession) }
                Spacer(minLength: 0)
                Button(action: openSetup) { Label("Setup", systemImage: "list.number") }
                Button(action: openSettings) { Label("Settings", systemImage: "gearshape") }
                    .help("Configure providers, Drive consent, and permissions")
            }
            if needsDriveConsent {
                Text("Enable Drive consent in Settings to run this mode.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var statusDetails: some View {
        VStack(alignment: .leading, spacing: 4) {
            Divider()
            if let activity {
                Label(activity.title, systemImage: activity.icon).fontWeight(.semibold)
            }
            if let voiceStatus { Text(voiceStatus).foregroundStyle(.secondary) }
            if let sessionStatus {
                scrollableText(sessionStatus)
            }
            if liveSession.isRunning && (!liveSession.verifiedActions.isEmpty || !liveSession.unresolvedActions.isEmpty) {
                Text("\(liveSession.verifiedActions.count) verified · \(liveSession.unresolvedActions.count) unresolved")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .accessibilityAddTraits(.updatesFrequently)
    }

    private func transcriptReview(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Transcript").font(.caption.weight(.semibold))
            scrollableText(text).font(.callout)
            HStack {
                Button("Use transcript") {
                    editor.draft = text
                    editor.transcript = nil
                    editor.reviewingVoice = true
                    editor.voiceOpen = false
                    focusComposer()
                }
                Button("Discard transcript") { editor.transcript = nil }
            }
        }
    }

    private func scrollableText(_ text: String) -> some View {
        ViewThatFits(in: .vertical) {
            Text(text).fixedSize(horizontal: false, vertical: true)
            ScrollView { Text(text).frame(maxWidth: .infinity, alignment: .leading) }
        }
        .frame(maxHeight: 100, alignment: .topLeading)
        .textSelection(.enabled)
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
        if editor.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            editor.draft = text
            editor.reviewingVoice = true
            editor.voiceOpen = false
        } else {
            editor.transcript = text
        }
    }

    private func submit() {
        guard canSubmit else { return }
        let goal = editor.draft
        expanded = false
        fieldFocused = false
        // Once explicitly submitted, show the command result even if admission fails.
        editor.reviewingVoice = false
        voice.reset()
        liveSession.sendCommand(goal, mode: liveSession.activeMode)
        if liveSession.isRunning {
            editor.draft = ""
            editor.voiceOpen = false
            editor.optionsOpen = false
        } else {
            expanded = true
            focusComposer()
        }
    }
}
