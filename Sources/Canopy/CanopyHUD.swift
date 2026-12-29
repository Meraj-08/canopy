import AppKit
import CanopyBrainClient
import CanopyOverlay
import CanopySpeech
import SwiftUI

@MainActor
final class HUDEditor: ObservableObject {
    var artwork: ((PipArtwork) -> Void)?
    var cloudPress = PipPress()
    var hitRegions: [CGRect] = []
    @Published var voiceOpen = false
    @Published var showsRunDetails = false
    @Published var hovering = false
    @Published var hoveringPanel = false
    @Published var dismissedReply: UUID?
    @Published var expandedReply: UUID?

    func toggleReply(_ id: UUID) {
        expandedReply = expandedReply == id ? nil : id
    }

    func showsHideButton(expanded: Bool) -> Bool {
        hovering || (!expanded && hoveringPanel)
    }

    func panelDidHide() {
        cloudPress = PipPress()
        hitRegions = []
        artwork = nil
        expandedReply = nil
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
    let openSettings: () -> Void
    let hideAssistant: () -> Void
    let maximumExpandedSize: CGSize
    let maximumCompactBubbleSize: CGSize?
    let tracksPassiveReplyTarget: Bool
    let openHistory: (() -> Void)?
    let compactReplyGeometryChanged: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @AppStorage("canopy.holdToTalk") private var holdToTalk = false
    @FocusState private var fieldFocused: Bool
    @ObservedObject private var voice: VoiceSession
    // A collapse removes the composer, but Pip and its Stop control remain.
    @StateObject private var panelTalk = PanelTalk()
    @ObservedObject var editor: HUDEditor
    @ObservedObject private var draft: GoalDraft
    @ObservedObject private var appNotes: AppNotes
    @ObservedObject private var pipWatch: PipWatchController
    private typealias ComposerPoseState = SwiftUI.State<HUDTransition.Pose>
    private typealias ComposerSizeState = SwiftUI.State<CGSize>
    @ComposerPoseState private var composerPose = .lowered
    @ComposerSizeState private var composerSize = .zero
    @StateObject private var appNotesEditor = AppNotesReviewEditor()

    init(liveSession: LiveSessionController, expanded: Binding<Bool>, openWorkspace: @escaping () -> Void,
         openSettings: @escaping () -> Void, editor: HUDEditor, hideAssistant: @escaping () -> Void,
         maximumExpandedSize: CGSize = CGSize(width: 446, height: 600),
         maximumCompactBubbleSize: CGSize? = CGSize(width: 328, height: 146),
         tracksPassiveReplyTarget: Bool = false,
         openHistory: (() -> Void)? = nil,
         compactReplyGeometryChanged: @escaping () -> Void = {}) {
        self.liveSession = liveSession
        _expanded = expanded
        self.openWorkspace = openWorkspace
        self.openSettings = openSettings
        self.editor = editor
        self.hideAssistant = hideAssistant
        self.maximumExpandedSize = maximumExpandedSize
        self.maximumCompactBubbleSize = maximumCompactBubbleSize
        self.tracksPassiveReplyTarget = tracksPassiveReplyTarget
        self.draft = liveSession.draft
        self.appNotes = liveSession.appNotes
        self.pipWatch = liveSession.pipWatch
        self.voice = liveSession.reviewedVoice
        self.openHistory = openHistory
        self.compactReplyGeometryChanged = compactReplyGeometryChanged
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

    private var canStop: Bool { liveSession.pipHideStopsWork }
    private var approvalPending: Bool { liveSession.isRunning && liveSession.pendingApproval != nil }
    private var panelHasStop: Bool {
        PanelSessionFacts.task(liveSession.taskView, sessionRunning: liveSession.isRunning).isRunning
    }

    private var compactActivity: Bool { !expanded && canStop }
    private var voiceAvailable: Bool { liveSession.hudLocalVoiceAvailable }
    private var sessionStatus: String? {
        if let reply = liveSession.streamingReply { return reply }
        if liveSession.companion.state == .stopped && phase == .reviewing {
            return liveSession.statusLine
        }
        guard !phase.hidesSessionDetails else { return nil }
        if voice.activity.hidesHUDSessionDetails(localVoiceAvailable: voiceAvailable) { return nil }
        let status = liveSession.statusLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if phase == .waiting && status == "Waiting for your review" { return nil }
        guard !status.isEmpty, status != "Ready",
              status.trimmingCharacters(in: CharacterSet(charactersIn: ".…")) != activity?.title else { return nil }
        return status
    }

    private var liveMic: Bool { liveSession.hudLiveMic }

    private var presentation: HUDPresentation {
        liveSession.hudPresentation(reduceMotion: reduceMotion)
    }

    private var phase: HUDActivity { presentation.activity }
    private var activity: HUDPresentation.Label? { presentation.compactLabel }
    private var compactStatusTitle: String? { presentation.startupAwareTitle }

    private var voiceStatus: String? {
        guard voiceAvailable else { return nil }
        if capturingVoice { return expanded && voice.activity == .listening ? voice.status : nil }
        if voice.activity == .cancelled && voice.status == "Stopped." { return nil }
        if phase == .reviewing { return expanded ? "Review the transcript before submitting." : nil }
        return voice.activity == .readyForReview || voice.status.isEmpty ? nil : voice.status
    }

    var body: some View {
        FittedPanel(maxSize: maximumExpandedSize) { hudLayout }
        .pipInput(editor)
        .environment(\.pipHideStopsWork, canStop)
        .environment(\.pipComposerFocus, $fieldFocused)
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
        .onDisappear {
            panelTalk.hudDidDisappear(liveSession)
            appNotesEditor.reset()
            liveSession.pipWatch.dismiss()
        }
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
                liveSession.pipDidCollapse(notes: appNotesEditor)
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
        let reply = expanded ? nil : liveSession.compactConversationBubble(dismissed: editor.dismissedReply)
        let replyID = reply?.id
        let trackedReplyID = tracksPassiveReplyTarget ? replyID : nil
        let bubbleSize = reply == nil ? nil : maximumCompactBubbleSize
        return VStack(spacing: expanded ? 5 : 2) {
            cloudButton
                .contextMenu { Button("Settings…", action: openSettings) }
                .zIndex(compactActivity ? 1 : 0)
            if expanded {
                if approvalPending {
                    VStack(spacing: 4) {
                        if let activity { Text(activity.title).font(.callout) }
                        HStack {
                            Button("Show the question", action: liveSession.bringPendingReviewForward)
                                .buttonStyle(.canopySecondary)
                            Button("Stop", role: .destructive, action: stop)
                        }
                    }.pipRegion()
                } else if canStop && (!panelHasStop || liveSession.liveEnabled) {
                    HStack {
                        if let activity { Text(activity.title).font(.callout) }
                        if liveSession.pipNeedsTaskStop && !panelHasStop {
                            Button("Stop task", role: .destructive, action: stop)
                        }
                    }.pipRegion()
                }
                HUDConnectionIndicator(health: liveSession.connectionHealth)
                FittedPanel(maxSize: maximumExpandedSize) {
                    VStack(alignment: .leading, spacing: 5) {
                        if let title = liveSession.hudTaskTitle { HUDTaskTitleView(title: title) }
                        WrittenHintPanel(session: liveSession, hints: liveSession.writtenHints)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let transcript = draft.pendingTranscript { transcriptReview(transcript) }
                        composer
                        watchPanel.frame(maxWidth: .infinity, alignment: .leading)
                        if let sessionStatus {
                            Text(verbatim: sessionStatus)
                                .lineLimit(liveSession.streamingReply == nil ? nil : 5)
                                .truncationMode(liveSession.streamingReply == nil ? .tail : .head)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .frame(maxWidth: expandedColumnWidth, alignment: .leading)
                }
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { composerSize = $0 }
                .pipRegion()
                .modifier(ComposerPresentation(pose: reduceMotion ? .rest : composerPose,
                                               height: composerSize.height))
            } else if (bubbleSize == nil && showsComposerExit) || showsCompactDetails {
                ZStack(alignment: .top) {
                    if bubbleSize == nil && showsComposerExit {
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
                    if showsCompactDetails {
                        compactDetails.frame(maxWidth: bubbleSize?.width).pipRegion()
                    }
                }
            }
            if !expanded {
                if let reply, let bubbleSize {
                    let readingFullAnswer = editor.expandedReply == reply.id
                    ConversationBubble(text: readingFullAnswer ? reply.fullText : reply.text,
                                       maximumSize: bubbleSize, isStreaming: reply.isStreaming,
                                       previewLines: readingFullAnswer ? nil : 3,
                                       readingFullAnswer: readingFullAnswer,
                                       open: { editor.toggleReply(reply.id) },
                                       dismiss: { editor.dismissedReply = reply.id })
                        .id(reply.id).pipRegion()
                } else if let reply, !reply.isStreaming {
                    replyReadyPill.buttonStyle(.plain)
                }
                watchPanel
                    .frame(maxWidth: 340).pipRegion()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .fixedSize()
        .onChange(of: reply, initial: true) { _, _ in compactReplyGeometryChanged() }
        .onChange(of: editor.expandedReply) { _, _ in compactReplyGeometryChanged() }
        .task(id: trackedReplyID) {
            guard trackedReplyID != nil else { return }
            await ConversationBubbleTargetTracking.watch(
                read: { liveSession.conversationBubbleTargetAXFrame },
                changed: compactReplyGeometryChanged
            )
        }
    }

    private var showsComposerExit: Bool {
        !reduceMotion && composerPose.opacity > 0 && composerSize != .zero
    }

    private var showsCompactDetails: Bool {
        activity != nil || voiceStatus != nil || compactSessionStatus != nil || launchVoiceIssue != nil
    }

    private var launchVoiceIssue: VoiceStartIssue? {
        guard liveSession.launchVoiceAttempted, !liveSession.micEnabled else { return nil }
        return liveSession.voiceStartIssue
    }

    private var compactSessionStatus: String? {
        switch phase {
        case .thinking, .working, .listening, .microphone, .requesting, .requestingScreen, .sharing:
            return nil
        default:
            break
        }
        guard let sessionStatus,
              sessionStatus != liveSession.conversationBubbleText?
                .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return sessionStatus
    }

    private var compactDetails: some View {
        VStack(spacing: 2) {
            if let compactStatusTitle, canStop {
                HStack(spacing: 1) {
                    Text(compactStatusTitle).font(.callout.weight(.medium))
                    if liveSession.pipNeedsTaskStop && liveSession.micEnabled {
                        Button {
                            liveSession.setMicrophoneEnabled(false)
                        } label: {
                            Image(systemName: "mic.slash")
                                .frame(width: 26, height: 27)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Turn off microphone")
                    }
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
                    .accessibilityLabel(liveSession.pipNeedsTaskStop ? "Stop task" : liveSession.micEnabled ? "Turn off microphone" : "Stop recording")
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
            if liveSession.showsLiveRequestHint && (phase == .listening || phase == .microphone) {
                pill { Text("Say “Canopy” before each request").accessibilityHint(LiveVoiceCopy.requests) }
            }
            if let voiceStatus, voiceStatus != activity?.title {
                detailPill(voiceStatus, icon: voice.activity == .blocked ? "exclamationmark.circle" : "waveform")
                    .buttonStyle(.plain)
            }
            if let compactSessionStatus {
                detailPill(compactSessionStatus, icon: nil).buttonStyle(.plain)
            }
            if let issue = launchVoiceIssue {
                VStack(spacing: 3) {
                    Label("Mic off", systemImage: "mic.slash").fontWeight(.medium)
                    Text(issue.message).multilineTextAlignment(.center)
                        .frame(maxWidth: 270).fixedSize(horizontal: false, vertical: true)
                }
                .font(.caption)
                .padding(8)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                HStack {
                    Button("Type instead") {
                        if liveSession.preparePreviewTyping() { expanded = true }
                    }
                    if let page = issue.settings {
                        Button("Settings…") {
                            liveSession.requestedSettingsPage = page
                            openSettings()
                        }
                    }
                }
                .controlSize(.small)
            }
        }
    }

    private func updateAppNotesTarget() {
        let app = NSWorkspace.shared.frontmostApplication
        appNotesEditor.updateActiveBundle(app?.isActive == true ? app?.bundleIdentifier : nil)
    }

    private var cloudButton: some View {
        PipButton(editor: editor, expanded: expanded, compactActivity: compactActivity,
                  artwork: PipArtwork(phase: phase, level: liveMic ? liveSession.companion.audioLevel : nil,
                                      enlarged: editor.hovering && !reduceMotion),
                  status: presentation.accessibilityValue, stopsWork: canStop,
                  toggle: {
                      if !expanded && !liveSession.accessibilityAllowed() {
                          _ = liveSession.preparePreviewTyping()
                      }
                      expanded.toggle()
                  }, openSettings: openSettings, hide: hide)
    }

    private func hide() {
        voice.reset()
        hideAssistant()
    }

    private var watchPanel: some View {
        PipWatchPanel(current: { [weak liveSession] in liveSession?.pipWatchTarget() },
                      allowed: { [weak liveSession] in liveSession?.conversations.isPrivate == false },
                      watch: pipWatch)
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
            if !holdToTalk && voiceAvailable {
                ReviewedInput(choice: liveSession.voiceChoice, voice: voice, beforeRecording: {
                    fieldFocused = false
                    liveSession.workspaceRecording = false
                }, canRecord: { liveSession.canRecord }, keepTyping: {}, onCommand: { text in
                    liveSession.draft.reviewShortcut(text, take: voice.deliveringTake)
                })
            }
            if liveSession.voiceDraftReview.stage == .available {
                Button("Review voice suggestion") {
                    if liveSession.revealVoiceDraft() { focusComposer() }
                }
                .buttonStyle(.link)
            }
            if liveSession.voiceDraftReview.stage == .editing {
                Text("Review before sending. This suggestion expires and clears if the target or access changes.")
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
                availableWidth: maximumExpandedSize.width,
                talk: panelTalk
            )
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
                    draft.loadTranscript(text)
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

    // Unlike the status pills, this button sits outside compactDetails' input region.
    var replyReadyPill: some View {
        detailPill("Reply ready", icon: "text.bubble").pipRegion()
    }

    private func detailPill(_ text: String, icon: String?) -> some View {
        Button { expanded = true } label: {
            pill {
                if let icon { Image(systemName: icon).accessibilityHidden(true) }
                Text(text).lineLimit(1).frame(maxWidth: 290)
            }
            .contentShape(Capsule())
        }
        .help("Open Canopy to read the full message")
        .accessibilityHint("Open Canopy to read the full message")
    }

    private func stop() {
        if voice.isActive { voice.stop() }
        if liveSession.pipNeedsTaskStop {
            liveSession.stopTask(
                stopTiming: .init(inputMs: ResponseTiming.currentUserInputEventMs(), surface: .assistantPanel)
            )
        } else if liveSession.micEnabled {
            liveSession.setMicrophoneEnabled(false)
        }
    }

    private func focusComposer() {
        fieldFocused = expanded && !capturingVoice && liveSession.pendingApproval == nil &&
            (!liveSession.isRunning || liveSession.canHandoffLesson)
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

private struct PipRegions: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

extension View {
    @MainActor func pipInput(_ editor: HUDEditor) -> some View {
        self
            .coordinateSpace(name: "assistant")
            .onPreferenceChange(PipRegions.self) { [weak editor] regions in
                MainActor.assumeIsolated { editor?.hitRegions = regions }
            }
    }

    func pipRegion() -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: PipRegions.self, value: [proxy.frame(in: .named("assistant"))])
        })
    }
}

// Only this value can cross into the shareable artwork window.
struct PipArtwork: View, Equatable {
    let phase: HUDActivity
    let level: Double?
    let enlarged: Bool

    var body: some View {
        CanopyHUDCloud(activity: phase, animatesPoses: true, liveMicrophoneLevel: level)
            .scaleEffect(enlarged ? 1.035 : 1)
    }
}

struct PipButton: View {
    @ObservedObject var editor: HUDEditor
    let expanded: Bool
    let compactActivity: Bool
    let artwork: PipArtwork
    let status: String?
    var stopsWork = false
    var hideLabel: String { stopsWork ? "Hide and stop" : "Hide Assistant" }
    let toggle: () -> Void
    let openSettings: () -> Void
    let hide: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func clickCloud() {
        if !editor.cloudPress.dragged { toggle() }
    }

    func clickHide() {
        if !editor.cloudPress.dragged { hide() }
    }

    var body: some View {
        Button(action: clickCloud) {
            Group {
                if editor.artwork != nil {
                    // Keep the input surface nontransparent to the window server.
                    CloudOutline().fill(.black.opacity(0.01)).frame(width: 67.2, height: 50.4)
                } else {
                    artwork
                }
            }
            .onChange(of: artwork, initial: true) { _, value in editor.artwork?(value) }
            // Keep the overlapping lip decorative so Stop receives the entire press.
            .contentShape(CloudOutline().intersection(Rectangle().offset(x: 0, y: compactActivity ? -8 : 0)))
            .frame(width: 72, height: 57)
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: editor.hovering)
        .accessibilityLabel(expanded ? "Collapse Canopy" : "Open Canopy")
        .accessibilityValue(status ?? "Ready")
        .help(expanded ? "Collapse Canopy" : "Open Canopy")
        .accessibilityAction(named: "Settings") { openSettings() }
        .accessibilityAction(named: Text(hideLabel), hide)
        .overlay(alignment: .topLeading) {
            if editor.showsHideButton(expanded: expanded) {
                hideButton
            }
        }
        .onHover { editor.hovering = $0 }
    }

    private var hideButton: some View {
        Button(action: clickHide) {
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
        .accessibilityLabel(hideLabel)
        .accessibilityHint("Reopen Canopy with the shortcut or Dock icon.")
        .help(hideLabel)
        .padding(.leading, 5)
    }
}

extension LiveSessionController {
    /// The user chose to type while desktop access or live voice is unavailable.
    /// A preview cannot act and the next task returns to the saved mode.
    @discardableResult
    func preparePreviewTyping() -> Bool {
        guard !isRunning, !liveEnabled, !reviewedVoice.isActive, pendingApproval == nil,
              historyCheck == nil, pausedTask == nil, !unresolvedIntentPanel.isPresenting else { return false }
        enterPlanOnly()
        launchVoiceAttempted = false
        return true
    }

    var pipHasWindowFrame: Bool {
        screenCaptureEnabled && pipCaptureConfirmed && windowStream?.consentIsCurrent == true &&
            executor?.captureHeld != true && executor?.scopeRevoked != true &&
            executor?.hasSensitiveContent != true
    }

    var pipHideStopsWork: Bool { pipNeedsSessionStop || reviewedVoice.isActive }

    func revalidatePipSuggestion(now: ContinuousClock.Instant = .now) {
        guard voiceDraftReview.stage != .idle else { return }
        expireVoiceDraft(now: now)
        if voiceDraftReview.stage != .idle && currentVoiceDraftBinding(recheckPrivacy: true) == nil {
            revokeVoiceDraftRecovery()
        }
    }

    // Only dismiss transient UI. Privacy and expiry still revoke voice drafts in the session.
    func pipDidCollapse(notes: AppNotesReviewEditor) {
        revalidatePipSuggestion()
        notes.reset()
        pipWatch.cancelPicker()
    }

    var pipNeedsSessionStop: Bool { pipNeedsTaskStop || liveEnabled }

    var pipNeedsTaskStop: Bool {
        isRunning || nativeActionPending || pendingApproval != nil || correctionPhase != .idle || pausedTask != nil
    }
}

private enum PipHideKey: EnvironmentKey {
    static let defaultValue = false
}

private enum PipFocusKey: EnvironmentKey {
    static var defaultValue: FocusState<Bool>.Binding? { nil }
}

extension EnvironmentValues {
    var pipHideStopsWork: Bool {
        get { self[PipHideKey.self] }
        set { self[PipHideKey.self] = newValue }
    }

    var pipComposerFocus: FocusState<Bool>.Binding? {
        get { self[PipFocusKey.self] }
        set { self[PipFocusKey.self] = newValue }
    }
}
