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
    @Published var textZoom = PipTextZoom()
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
        if let reply = liveSession.streamingReply {
            guard liveSession.hasGuidePanelReply else { return reply }
            return expanded ? liveSession.guidePanelText(reply, streaming: true) : nil
        }
        if liveSession.companion.state == .stopped && phase == .reviewing {
            return liveSession.statusLine
        }
        guard !phase.hidesSessionDetails else { return nil }
        if voice.activity.hidesHUDSessionDetails(localVoiceAvailable: voiceAvailable) { return nil }
        let status = liveSession.statusLine.trimmingCharacters(in: .whitespacesAndNewlines)
        // The expanded panel already presents this outcome in its scrollable reply row.
        if let text = liveSession.panelReplyText,
           status == text.trimmingCharacters(in: .whitespacesAndNewlines) { return nil }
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
        .environment(\.pipTextZoom, editor.textZoom)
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
            liveSession.composerFocusChanged(nil)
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
        .onChange(of: fieldFocused) { _, focused in
            guard focused, expanded else { return liveSession.composerFocusChanged(nil) }
            let field = $fieldFocused
            liveSession.composerFocusChanged { field.wrappedValue && NSApp.keyWindow is AssistantPanel }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
            if note.object is AssistantPanel { liveSession.composerFocusChanged(nil) }
        }
        .onChange(of: liveSession.isRunning) { _, running in
            if !running, liveSession.pendingMotion != nil || liveSession.pendingDraftCorrection != nil { focusComposer() }
        }
        .onChange(of: draft.text) { _, _ in appNotesEditor.reset() }
        .onChange(of: canStop) { _, busy in
            if busy { liveSession.pipWatch.cancelPicker() }
            appNotesEditor.reset()
        }
        .onChange(of: liveSession.activeMode) { _, _ in appNotesEditor.reset() }
        .onChange(of: expanded) { _, expanded in
            if !expanded {
                liveSession.composerFocusChanged(nil)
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
        // An exiting composer is decorative. Give the compact reply the space
        // immediately so its fallback control stays inside the panel on collapse.
        let showingComposerExit = reply == nil && showsComposerExit
        return VStack(spacing: expanded ? 5 : 2) {
            cloudButton
                .contextMenu {
                    Button("Larger Text (⌘+)") { editor.textZoom.apply(.larger) }
                        .disabled(editor.textZoom.extraPoints == 8)
                    Button("Smaller Text (⌘−)") { editor.textZoom.apply(.smaller) }
                        .disabled(editor.textZoom.extraPoints == 0)
                    Button("Actual Size (⌘0)") { editor.textZoom.apply(.reset) }
                    Divider()
                    Button("Settings…", action: openSettings)
                }
                .zIndex(compactActivity ? 1 : 0)
            if expanded {
                if approvalPending {
                    VStack(spacing: 4) {
                        if let activity { Text(activity.title).font(editor.textZoom.font(.callout, size: 12)) }
                        HStack {
                            Button("Show the question", action: liveSession.bringPendingReviewForward)
                                .buttonStyle(.canopySecondary)
                            Button("Stop", role: .destructive, action: stop)
                        }
                    }
                    .frame(maxWidth: expandedColumnWidth)
                    .fixedSize(horizontal: false, vertical: true)
                    .pipRegion()
                } else if canStop && (!panelHasStop || liveSession.liveEnabled || editor.textZoom.extraPoints > 0) {
                    HStack {
                        if let activity { Text(activity.title).font(editor.textZoom.font(.callout, size: 12)) }
                        // Keep Stop above scrolling text when zoom can push the task header offscreen.
                        if !panelHasStop || editor.textZoom.extraPoints > 0 {
                            expandedStopButton
                        }
                    }
                    .frame(maxWidth: expandedColumnWidth)
                    .fixedSize(horizontal: false, vertical: true)
                    .pipRegion()
                }
                HUDConnectionIndicator(health: liveSession.connectionHealth)
                FittedPanel(maxSize: maximumExpandedSize, fitsRemainingHeight: true) {
                    ScrollView(.vertical) {
                        VStack(alignment: .leading, spacing: 5) {
                            if let title = liveSession.hudTaskTitle { HUDTaskTitleView(title: title) }
                            WrittenHintPanel(session: liveSession, hints: liveSession.writtenHints)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            if let transcript = draft.pendingTranscript { transcriptReview(transcript) }
                            composer
                            watchPanel.frame(maxWidth: .infinity, alignment: .leading)
                            if let sessionStatus {
                                Text(verbatim: sessionStatus)
                                    #if DEBUG
                                    .preference(key: RenderedPanelLines.self, value: [sessionStatus])
                                    #endif
                                    .lineLimit(liveSession.streamingReply == nil ? nil : 5)
                                    .truncationMode(liveSession.streamingReply == nil ? .tail : .head)
                                    .font(editor.textZoom.font(.caption, size: 11))
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    // Open Command Panel enables Tab navigation without
                                    // making the passive compact window take focus.
                                    .focusable(liveSession.hasGuidePanelReply && liveSession.streamingReply == nil)
                            }
                        }
                        .frame(maxWidth: expandedColumnWidth, alignment: .leading)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(width: expandedColumnWidth)
                }
                .onGeometryChange(for: CGSize.self, of: { $0.size }) { composerSize = $0 }
                .pipRegion()
                .modifier(ComposerPresentation(pose: reduceMotion ? .rest : composerPose,
                                               height: composerSize.height))
            } else if showingComposerExit || showsCompactDetails {
                ZStack(alignment: .top) {
                    if showingComposerExit {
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
                        compactDetails(bubbleSize).pipStatusFrame(bubbleSize).pipRegion()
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
                        .pipReadableReply(zoom: editor.textZoom).id(reply.id)
                        .onChange(of: editor.textZoom) { _, _ in compactReplyGeometryChanged() }
                } else if let reply, !reply.isStreaming {
                    replyReadyPill.buttonStyle(.plain)
                }
                watchPanel
                    .frame(maxWidth: 340).pipRegion()
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            }
        }
        .pipReplyBudget(bubbleSize)
        .pipReplyFallback { overflowReplyButton.buttonStyle(.plain) }
        .pipStatusFallback(expanded: $expanded)
        .fixedSize(horizontal: true, vertical: !expanded)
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

    var expandedStopButton: some View {
        let label = Text(verbatim: liveSession.pipStopLabel)
        return Button(role: .destructive, action: stop) { label }
            .help(liveSession.pipStopLabel)
            #if DEBUG
            .reportStopControl(label)
            #endif
    }

    var compactStopButton: some View {
        capturePill(title: compactStatusTitle ?? "").stopButton
    }

    func capturePill(title: String) -> PipCapturePill {
        PipCapturePill(title: title, zoom: editor.textZoom,
                       stopLabel: liveSession.pipStopLabel, stop: stop,
                       endVoice: liveSession.pipNeedsTaskStop && liveSession.micEnabled
                           ? { liveSession.setMicrophoneEnabled(false) } : nil)
    }

    @ViewBuilder
    private func compactDetails(_ bubble: CGSize?) -> some View {
        let voiceMessage = voiceStatus == activity?.title ? nil : voiceStatus
        let messages = [voiceMessage, compactSessionStatus, launchVoiceIssue?.message].compactMap { $0 }
        if let bubble, !messages.isEmpty {
            PipStatusBudget(bubble: bubble) {
                ViewThatFits(in: .vertical) {
                    allCompactDetails.fixedSize(horizontal: false, vertical: true)
                    VStack(spacing: 0) { compactDisclosure }
                        .preference(key: PipStatusOverflow.self, value: messages.joined(separator: "\n"))
                }
            }
        } else {
            allCompactDetails
        }
    }

    @ViewBuilder
    private var compactDisclosure: some View {
        if let compactStatusTitle, canStop {
            capturePill(title: compactStatusTitle)
                .buttonStyle(.plain)
                #if DEBUG
                .reportCompactFrame(.disclosure, compactStatusTitle)
                #endif
                // Pip's 60×45 canvas extends a little beyond the neutral 56×42 body.
                .padding(.top, phase.expression == .neutral ? -11 : -9)
        } else if let activity {
            pill {
                Label(activity.title, systemImage: activity.icon)
                    .font(editor.textZoom.font(.caption.weight(.medium), size: 11, weight: .medium))
            }
        }
    }

    private var allCompactDetails: some View {
        VStack(spacing: 2) {
            compactDisclosure
            if liveSession.showsLiveRequestHint && (phase == .listening || phase == .microphone) {
                pill { Text("Say “Canopy” before each request").accessibilityHint(LiveVoiceCopy.requests) }
            }
            if let voiceStatus, voiceStatus != activity?.title {
                detailPill(voiceStatus, icon: voice.activity == .blocked ? "exclamationmark.circle" : "waveform")
                    .buttonStyle(.plain)
            }
            if let compactSessionStatus {
                detailPill(compactSessionStatus, icon: nil).buttonStyle(.plain)
                    #if DEBUG
                    .reportCompactFrame(.message, compactSessionStatus)
                    #endif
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

    var overflowReplyButton: some View { PipOverflowReplyButton(expanded: $expanded) }

    var activeAppBundle: @MainActor () -> String? = {
        let app = NSWorkspace.shared.frontmostApplication
        return app?.isActive == true ? app?.bundleIdentifier : nil
    }

    private func updateAppNotesTarget() {
        appNotesEditor.updateActiveBundle(activeAppBundle())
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
                    .font(editor.textZoom.font(.caption, size: 11))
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
                    .font(editor.textZoom.font(.caption, size: 11))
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
                .font(editor.textZoom.font(.callout, size: 12))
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
            // Keep fractional SwiftUI alignment inside the integral AppKit frame.
            .padding(.horizontal, 1)
    }

    private func detailPill(_ text: String, icon: String?) -> some View {
        Button { expanded = true } label: {
            pill {
                if let icon { Image(systemName: icon).accessibilityHidden(true) }
                Text(text)
                    .font(editor.textZoom.font(.caption.weight(.medium), size: 11, weight: .medium))
                    .lineLimit(editor.textZoom.extraPoints == 0 ? 1 : 2)
                    .frame(maxWidth: 290)
            }
            .contentShape(Capsule())
        }
        .help("Open Canopy to read the full message")
        .accessibilityHint("Open Canopy to read the full message")
    }

    private func stop() {
        liveSession.stopPipActivity(on: .assistantPanel)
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
    var fitsRemainingHeight = false

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let view = subviews.first else { return .zero }
        let fitted = view.sizeThatFits(ProposedViewSize(width: maxSize.width, height: nil))
        let available = fitsRemainingHeight ? (proposal.height ?? maxSize.height) : maxSize.height
        let height = min(fitted.height, maxSize.height, available)
        return CGSize(width: min(fitted.width, maxSize.width), height: height)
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

/// Register the controls themselves because the top of this row overlaps the cloud.
struct PipCapturePill: View {
    let title: String
    let zoom: PipTextZoom
    let stopLabel: String
    let stop: () -> Void
    let endVoice: (() -> Void)?

    var stopButton: some View {
        Button(role: .destructive, action: stop) {
            RoundedRectangle(cornerRadius: 1.2)
                .fill(.black)
                .frame(width: 6, height: 6)
                .frame(width: 16, height: 16)
                .background(.white, in: Circle())
                .frame(width: 27, height: 27)
                .contentShape(Circle())
        }
        .accessibilityLabel(stopLabel)
        .help(stopLabel)
        .pipRegion()
        #if DEBUG
        .reportStopControl(nil)
        #endif
    }

    var body: some View {
        HStack(spacing: 1) {
            DisclosureLayout {
                Text(title).font(zoom.font(.callout.weight(.medium), size: 12, weight: .medium))
            }
            .frame(maxWidth: DisclosureLayout.maximumWidth)
            .layoutPriority(-1)
            if let endVoice {
                Button(action: endVoice) {
                    Image(systemName: "mic.slash")
                        .frame(width: 26, height: 27)
                }
                .accessibilityLabel("Turn off microphone and stop session")
                .help("Turn off microphone and stop session")
                .pipRegion()
            }
            stopButton
        }
        .padding(.leading, 10)
        .padding(.trailing, 1)
        .padding(.vertical, 1)
        .background(.regularMaterial, in: Capsule())
        .overlay { Capsule().strokeBorder(.primary.opacity(0.12)).allowsHitTesting(false) }
    }

    // AppKit asks for the ideal size without a width. Measure wrapping at
    // the same cap used for display so the host includes every line.
    private struct DisclosureLayout: Layout {
        static let maximumWidth: CGFloat = 260

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let width = min(proposal.width ?? Self.maximumWidth, Self.maximumWidth)
            return subviews[0].sizeThatFits(.init(width: width, height: nil))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            subviews[0].place(at: bounds.origin, proposal: .init(width: bounds.width, height: nil))
        }
    }
}

struct PipOverflowReplyButton: View {
    @Binding var expanded: Bool

    var body: some View {
        Button { expanded = true } label: {
            Image(systemName: "text.bubble")
                .frame(width: 36, height: 36)
                .background(.regularMaterial, in: Circle())
        }
        .accessibilityLabel("Reply ready")
        .help("Open Canopy to read the full message")
        .pipRegion()
    }
}

// AppKit asks for an ideal height before it sizes the host. Give ViewThatFits
// the real vertical budget even during that unconstrained measurement.
struct PipStatusBudget: Layout {
    let bubble: CGSize

    private var proposal: ProposedViewSize {
        // The cloud is 57 points high with two 2-point gaps around the status.
        .init(width: bubble.width, height: bubble.height + ConversationBubblePlacement.chromeHeight - 57 - 4)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(self.proposal)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, proposal: self.proposal)
    }
}

struct PipStatusOverflow: PreferenceKey {
    static let defaultValue = ""
    static func reduce(value: inout String, nextValue: () -> String) {
        if value.isEmpty { value = nextValue() }
    }
}

struct PipStatusButton: View {
    let message: String
    @Binding var expanded: Bool

    var body: some View {
        Button { expanded = true } label: {
            Image(systemName: "exclamationmark.bubble")
                .frame(width: 36, height: 36)
                .background(.regularMaterial, in: Circle())
        }
        .accessibilityLabel("Open status details")
        .accessibilityValue(Text(verbatim: message))
        .accessibilityHint("Read the full message in the command panel.")
        .help(Text(verbatim: message))
        .pipRegion()
        #if DEBUG
        .reportCompactFrame(.message, message)
        #endif
    }
}

extension View {
    func pipStatusFallback(expanded: Binding<Bool>) -> some View {
        overlayPreferenceValue(PipStatusOverflow.self, alignment: .topLeading) { message in
            if !message.isEmpty {
                PipStatusButton(message: message, expanded: expanded).buttonStyle(.plain).padding(6)
            }
        }
    }
}

private struct PipReplyOverflow: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

extension ConversationBubble {
    @ViewBuilder func pipReadableReply(zoom: PipTextZoom) -> some View {
        let pointSize: CGFloat = 12
        let font = NSFont.systemFont(ofSize: pointSize + CGFloat(zoom.extraPoints))
        let minimum = max(ConversationBubblePlacement.minimumBubbleHeight,
                          Self.minimumReadableHeight(for: font))
        // Keep the fallback beside the cloud even when there is no disclosure.
        let overflow = Color.clear.frame(width: maximumSize.width, height: 0)
            .allowsHitTesting(false).preference(key: PipReplyOverflow.self, value: true)
        if maximumSize.height < minimum {
            overflow
        } else {
            // A disclosure can leave less than one line even when the cap is ample.
            ViewThatFits(in: .vertical) {
                self.frame(minHeight: minimum).pipRegion()
                self.frame(minHeight: minimum, idealHeight: minimum).pipRegion()
                overflow
            }
            .font(zoom.font(.callout, size: pointSize))
        }
    }
}

extension View {
    func pipReplyFallback<ButtonView: View>(@ViewBuilder button: @escaping () -> ButtonView) -> some View {
        overlayPreferenceValue(PipReplyOverflow.self, alignment: .topTrailing) { overflow in
            if overflow {
                button().padding(6)
            }
        }
    }
}

#if DEBUG
struct CompactHUDFrames: PreferenceKey {
    enum Part { case cloud, hide, disclosure, message }
    struct Item: Equatable {
        let part: Part
        let text: String
        let rect: CGRect
    }
    static let defaultValue: [Item] = []
    static func reduce(value: inout [Item], nextValue: () -> [Item]) { value += nextValue() }
}

private extension View {
    func reportCompactFrame(_ part: CompactHUDFrames.Part, _ text: String = "") -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: CompactHUDFrames.self, value: [
                .init(part: part, text: text, rect: proxy.frame(in: .named("assistant")))
            ])
        })
    }
}

/// Hidden hosts have no AX children. Report the laid-out button in the same
/// coordinates as the input regions, including its visible Text when expanded.
struct RenderedStopControl: PreferenceKey {
    struct Control: Equatable {
        let label: Text?
        let frame: CGRect
    }
    static let defaultValue: [Control] = []
    static func reduce(value: inout [Control], nextValue: () -> [Control]) { value += nextValue() }
}

private extension View {
    func reportStopControl(_ label: Text?) -> some View {
        background(GeometryReader { proxy in
            Color.clear.preference(key: RenderedStopControl.self, value: [
                .init(label: label, frame: proxy.frame(in: .named("assistant")))
            ])
        })
    }
}
#endif

private struct PipRegions: PreferenceKey {
    static let defaultValue: [CGRect] = []
    static func reduce(value: inout [CGRect], nextValue: () -> [CGRect]) { value += nextValue() }
}

extension View {
    // Measure wrapped disclosures at the same width used for display. A flexible
    // maximum lets AppKit underestimate their height when it asks for fittingSize.
    func pipStatusFrame(_ bubble: CGSize?) -> some View {
        frame(width: bubble?.width).fixedSize(horizontal: false, vertical: bubble != nil)
    }

    // Keep controls at their natural height. The reply can scroll when a
    // multiline disclosure needs more than the space reserved by placement.
    func pipReplyBudget(_ bubble: CGSize?) -> some View {
        frame(maxHeight: bubble.map { $0.height + ConversationBubblePlacement.chromeHeight })
    }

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
        cloudButton
            #if DEBUG
            .reportCompactFrame(.cloud)
            #endif
            .accessibilityAction(named: Text("Larger text")) { editor.textZoom.apply(.larger) }
            .accessibilityAction(named: Text("Smaller text")) { editor.textZoom.apply(.smaller) }
            .overlay(alignment: .topLeading) {
                if editor.showsHideButton(expanded: expanded) {
                    hideButton
                }
            }
            .onHover { editor.hovering = $0 }
    }

    private var cloudButton: some View {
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
        #if DEBUG
        .reportCompactFrame(.hide, hideLabel)
        #endif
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
