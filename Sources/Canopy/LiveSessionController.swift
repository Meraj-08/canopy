import AppKit
import Combine
import CryptoKit
import CanopyBrainClient
import CanopyCursor
import CanopyOverlay
import CanopySpeech
import Foundation
import os
import SwiftUI

/// End-to-end live macOS runtime coordinator connecting:
/// `BrainProcessManager` -> `BrainConnection` (WebSocket) -> `WindowFrameStream` (ScreenCaptureKit)
/// + `AudioCaptureStreamer` (AVAudioEngine) + `OverlayWindowController` + `LiveCGEventDriver` (Esc×2).
@MainActor
final class LiveSessionController: ObservableObject {
    let pipWatch: PipWatchController
    let writtenHints = WrittenHintController()

    var writtenHintsAllowed: Bool {
        let cap = preferences.effective.maxSpendUSD
        return !preferences.unreadable && hasPlannerModel && canRecord && lesson == nil && lessonResume == nil && !external &&
            !conversations.isPrivate && !plannerLocalOnly &&
            !requiresFreshSetupPlan && cap.isFinite && cap > 0
    }

    func requestWrittenHint(_ question: String, request: UUID) async throws -> String {
        guard admitRequest(question), writtenHintsAllowed, await processManager.isRunning,
              let plan = await processManager.activePlan, !plan.localOnly, plan.isLoopbackHost,
              let token = await processManager.ownerToken, plan.maxSpendUSD.isFinite, plan.maxSpendUSD > 0
        else { throw CancellationError() }
        let cap = min(0.25, plan.maxSpendUSD, remainingAllowance)
        guard cap > 0 else { throw CancellationError() }
        let client = BrainConnection(url: plan.websocketURL, ownerToken: token)
        return try await client.googleWrittenHint(question: question, cap: cap, reserve: { [weak self] in
            guard let self, self.writtenHints.request == request, self.writtenHintsAllowed,
                  self.remainingAllowance >= cap else { return false }
            // This separate socket reports no settlement. Keep the full upper bound.
            self.hintReservationsUSD += cap
            return true
        }) { [weak self] in
            guard let self else { return false }
            return self.writtenHints.request == request && self.writtenHintsAllowed
        }
    }

    func pipWatchTarget() -> DesktopTarget? {
        guard canRecord, activeMode != .dryRun, !conversations.isPrivate else { return nil }
        return foreground()
    }

    var backgroundWindow: @MainActor (pid_t) -> DesktopTarget? = DesktopTarget.backgroundWindow
    @Published var appExperience = AppExperience()
    @Published var backgroundSchedule = BackgroundSchedule()
    lazy var submitBackgroundStep: (String, DesktopTarget) -> Bool = { [weak self] goal, target in
        self?.submitCommand(goal, mode: .background, notes: nil, routedTarget: target) == true
    }
    var backgroundDocument: @MainActor (DesktopTarget) -> Data? = DesktopTarget.backgroundDocument
    var frontmostPID: @MainActor () -> pid_t? = { NSWorkspace.shared.frontmostApplication?.processIdentifier }
    let draft = GoalDraft()
    let conversations: ConversationStore
    var historyQueryNow: () -> Date = Date.init
    var historyQueryCalendar: Calendar?
    var historyQueryDay: HistoricalTaskQuery.Day?
    var localMemoryDisplay: AnyCancellable?
    private var provenanceReloadObserver: AnyCancellable?
    let appNotes: AppNotes
    var memoryMutationExpiry: Task<Void, Never>?
    var memoryMutationPreview: MemoryMutationPreview? {
        didSet {
            memoryMutationExpiry?.cancel()
            memoryMutationExpiry = nil
        }
    }
    let reviewedVoice = VoiceSession()
    var pendingSpokenPoints: [SpokenPoint]?
    let voiceChoice: VoiceChoice
    var requestedVoice: VoiceRoute?
    // Keep the Start click's target only until the asynchronous route is confirmed.
    var voiceStartupTarget: DesktopTarget?
    @Published var voiceDraftReview = VoiceDraftReview()
    @Published var livePartialTranscript = ""
    @Published var streamingReply: String?
    var replyTurn: ReplyTurn?
    let preliminarySpeech = PreliminarySpeechCoordinator(clock: ResponseTiming.uptimeMs)
    var voiceDraftBinding: VoiceDraftBinding?
    var removeVoiceDraftFocus: (() -> Void)?
    var voiceDraftActivationObserver: NSObjectProtocol?
    static let voiceDraftPrompt = "Review the voice suggestion or type your request."
    static let voiceDraftRetry = "I couldn’t verify the words. Repeat after “Canopy” or type your request."
    var interruptedEdit: InterruptedEdit?
    var voiceWatch: Task<Void, Never>?
    var voiceStartupTask: Task<Void, Never>?
    var liveVoiceEntryID: UUID?
    var retiringVoice: RetiringVoice?
    var takeoverSpeech: TakeoverSpeech?
    var takeoverHandsOff: (ContinuousClock.Instant) -> Bool = { TakeoverSpeech.handsOff(since: $0) }
    var localVoicePause = LocalVoicePause()
    // While replacing a stopped task's socket, keep the device open but discard every sample.
    var captureID: UUID?
    @Published var voiceHandoff: Task<Void, Never>?
    var handoffConnect: @MainActor (LiveSessionController) async throws -> Void = {
        try await $0.ensureConnected(mode: $0.activeMode)
    }
    var handoffStart: @MainActor (BrainConnection, VoiceRoute, Bool, Bool) async throws -> Void = { conn, route, drive, controls in
        try await conn.setLive(true, route: route, liveCorrections: !controls,
                               strokeRevisions: drive && !controls, controlsOnly: controls)
    }
    lazy var captureDeviceCurrent: @MainActor () -> Bool = { [weak self] in self?.inputMonitor.isCurrent == true }
    var sendVoicePCM: @MainActor (BrainConnection, Data, UInt32) async throws -> Void = { conn, pcm, seq in
        try await conn.sendAudioPCM16(pcm, seq: seq)
    }
    var acceptAudioAfter: ContinuousClock.Instant?
    var lastAudio = ContinuousClock.now
    var confirmedVoice: VoiceRoute? { isLiveStreaming ? requestedVoice : nil }
    var workspaceRecording = false
    let inputMonitor = VoiceInputDeviceMonitor()
    private var correctionEditWatch: AnyCancellable?
    var pendingDraftCorrection: PendingDraftCorrection? {
        willSet {
            if let pendingDraftCorrection { takeoverDetector?.endComposer(.draft(pendingDraftCorrection.entry)) }
            if newValue != nil { pendingMotion = nil }
        }
        didSet {
            correctionEditWatch = nil
            guard let pending = pendingDraftCorrection else { return }
            correctionEditWatch = draft.$text.dropFirst().sink { [weak self, weak pending] next in
                guard let self, let pending, self.pendingDraftCorrection === pending else { return }
                if !self.draft.assigningEditorText || next.isEmpty || !self.composerFocused ||
                    self.takeoverDetector?.editedComposer(.draft(pending.entry)) != true ||
                    (!self.draft.text.isEmpty && !self.draft.isTypedSubmission(self.draft.text)) {
                    self.pendingDraftCorrection = nil
                }
            }
        }
    }
    var currentTurn: ConversationTurn?
    var clarifyingParagraph = false
    var paragraphEdit: ParagraphEdit?
    var pausedParagraph = false
    var heldParagraph: ParagraphHandoff?
    var paragraphSent = false
    var observeDocuments: @MainActor () -> ParagraphDocuments? = ParagraphDocuments.observe
    var paragraphCaret: @MainActor (ParagraphDocuments.Stamp) -> NSRange? = { $0.selection }
    var captureParagraph: @MainActor (DesktopTarget, SpokenPoint?, Bool) -> ParagraphSource? = {
        ParagraphSource.capture($0, cue: $1, requireSelection: $2)
    }
    var paragraph: ParagraphHandoff?
    var paragraphReceipt: EditDestination<AXUIElement>?
    var composerFocus: (@MainActor () -> Bool)?
    var composerFocused: Bool { composerFocus?() == true }
    var pendingMotion: PendingMotion? {
        willSet {
            if let pendingMotion { takeoverDetector?.endComposer(.motion(pendingMotion.grantID)) }
            if newValue != nil { pendingDraftCorrection = nil }
        }
    }

    func retireComposer() {
        cancelDraftCheck()
        pendingMotion = nil
        pendingDraftCorrection = nil
    }
    var continuity: (scope: ContinuityScope, retiredSource: DesktopTarget?)?
    var editReviews = EditReviewAdmission()
    @Published var textEditFirstFailure: String?
    var tracingTextEdit = false
    static let textEditLog = Logger(subsystem: "dev.canopy.Canopy", category: "TextEditEntry")
    @Published var activeEntryID: UUID? {
        didSet {
            if activeEntryID != oldValue {
                retireComposer()
                instantReplyEntryID = nil
            }
        }
    }
    /// Instant commands retain a checked outcome, but their text is also a written reply.
    var instantReplyEntryID: UUID?
    @Published var taskView = TaskView()
    var productionE2EObserver: ((ProductionE2ERuntimeEvent) -> Void)?
    var productionE2ETargetDocument: URL?
    var taskState: TaskState { taskView.state }
    var blocker: Blocker? { taskView.blocker }
    @Published var pendingApproval: String? {
        didSet {
            if pendingApproval != nil { taskView.state = .asking }
            else if taskState == .asking { taskView.state = .working }
        }
    }
    @Published var targetBundle: String?
    @Published private(set) var contextRevision = 0
    var activeRequest: String? {
        guard isRunning, let activeEntryID else { return nil }
        return conversations.selectedConversation?.entries.first {
            $0.id == activeEntryID && $0.status == .running
        }?.goal
    }
    var canRecord: Bool {
        hudVisible != false && draft.pendingTranscript == nil && !isRunning && !liveEnabled && !nativeActionPending && !reviewedVoice.isActive
    }
    var canSubmitDraft: Bool {
        guard hudVisible != false, draft.pendingTranscript == nil, !reviewedVoice.isActive else { return false }
        if reviewedWatchSubmission?.isStop == true { return true }
        if correctionControlAvailable(draft.text) || asksLiveView(draft.text) { return true }
        return !nativeActionPending &&
            !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (voiceDraftReview.stage != .editing || VoiceDraftCommand(draft: draft.text) != nil) &&
            (!isRunning || PhotoshopLesson.acceptsTypedHandoff(draft.text, waitingForClick: canHandoffLesson))
    }

    enum WatchSubmission: Equatable {
        case stopAll, stopWatch
        case explain(String)
        case offer(PipWatchKind, PipWatchNotification, PipWatchLanguage)

        @MainActor
        static func classify(_ text: String, mode: BrainExecutionMode,
                             enabled: Bool = PipWatchIntent.isEnabled) -> Self? {
            // Words in a quoted fact or note are data, never a Watch request.
            guard MemoryMutation.parse(text) == nil else { return nil }
            switch PipWatchIntent.reviewed(text, enabled: true) {
            case .globalStop: return .stopAll
            case .stopWatching: return .stopWatch
            case nil: return nil
            // A topic like “export .mat files” can trigger Watch clarification.
            // Leave local queries to the dispatcher without recording a Watch turn.
            case _ where LiveSessionController.isLocalMemoryQuery(text): return nil
            case .propose where mode == .dryRun, .clarify where mode == .dryRun, .clarifyText where mode == .dryRun:
                return .explain("Choose an active mode, then use the Watch picker to review and start watching.")
            case .propose where !enabled, .clarify where !enabled, .clarifyText where !enabled:
                return .explain("Use the Watch picker to choose a job and start watching.")
            case .propose(let kind, let notification, let language):
                return .offer(kind, notification, language)
            case .clarify:
                return .explain("Which visible export, build, upload, render or download should I watch?")
            case .clarifyText(let language):
                return .explain(language.choose("Which exact text should I watch for? Focus the window you want to watch.",
                                                "कौन-सा सटीक टेक्स्ट देखूँ? चुनी हुई विंडो सामने लाएँ।",
                                                "Kaunsa exact text dekhun? Apni window saamne laayein."))
            }
        }

        var isStop: Bool { self == .stopAll || self == .stopWatch }
    }

    var reviewedWatchSubmission: WatchSubmission? {
        guard voiceDraftReview.stage != .editing else { return nil }
        return WatchSubmission.classify(draft.text, mode: activeMode)
    }

    var canRequestUndo: Bool {
        canRecord && connectionState == .connected && boundTarget != nil &&
            (activeMode == .drive || activeMode == .background) &&
            executor?.hasRecordedWindowPlacement == true
    }

    func bringPendingReviewForward() {
        guard isRunning, pendingApproval != nil else { return }
        reviewPanel.reveal()
    }

    @discardableResult
    func submitDraft(destination: UUID? = nil) -> Bool {
        guard canSubmitDraft, admitRequest(draft.text) else { return false }
        if handleDraftCorrection(draft.text, typed: destination == nil && voiceDraftReview.stage == .idle) {
            return false
        }
        let pointing = draft.spokenRequest
        if pointing != nil && pointing?.points == nil {
            draft.notice = Self.pointAgain
            statusLine = draft.notice
            companion.displayVoiceFeedback(draft.notice)
            return false
        }
        if let destination {
            guard let route = backgroundDestinations.first(where: { $0.id == destination }),
                  backgroundWindow(route.target.pid) == route.target else {
                draft.notice = "Window changed. Focus the intended window and try again."
                return false
            }
        }
        // Only a terminal local reply can proceed without desktop permissions.
        // submitCommand refuses a classifier hit even if no handler accepts it.
        let localReply = destination == nil && voiceDraftReview.stage != .editing && requiresLocalMemoryReply(draft.text)
        if !localReply, reviewedWatchSubmission == nil, !correctionControlAvailable(draft.text), !asksLiveView(draft.text) {
            guard canBeginTyped() else { return false }
            if activeMode == .drive {
                if case .check(let token, _, _) = historyCheck, let conn = connection,
                   canCheckHistory(token, on: conn) {
                    draft.notice = Self.pendingHistoryCheckDraftNotice
                    statusLine = "Check the app and confirm above before sending a new request."
                    return false
                }
                if reviewUnresolvedDriveIntent() { return false }
            }
        }
        if pointing?.route == .paragraphSource {
            // This cue identifies text to read. Never submit it as a gesture.
            guard destination == nil, activeMode == .drive, !external, voiceDraftReview.stage != .editing,
                  let intent = ParagraphIntent(draft.text), acceptsFollowUp(draft.text, target: foreground(),
                      mode: activeMode, ordinarySubmission: true),
                  handleParagraph(intent, request: draft.text, cue: pointing?.points?.first) else { return false }
        } else if let points = pointing?.points {
            guard destination == nil, activeMode == .drive, !external, voiceDraftReview.stage != .editing,
                  screenCaptureEnabled, picturesAllowed, !micEnabled else {
                draft.notice = "Use Act and share the window you pointed at before submitting."
                statusLine = draft.notice
                return false
            }
            guard submitCommand(draft.text, mode: activeMode, notes: nil, spokenPoints: points) else { return false }
        } else if let destination {
            guard let route = backgroundDestinations.first(where: { $0.id == destination }),
                  submitCommand(draft.text, mode: .background, notes: nil, routedTarget: route.target)
            else { return false }
        } else if voiceDraftReview.stage == .editing {
            guard let command = VoiceDraftCommand(draft: draft.text),
                  let binding = currentVoiceDraftBinding(recheckPrivacy: true),
                  voiceDraftReview.isCurrent(now: .now) else {
                discardVoiceDraft()
                return false
            }
            guard submitCommand(command.text, mode: activeMode, notes: nil, requiredReviewTarget: binding.target)
            else { return false }
        } else {
            let previous = currentTurn
            guard sendCommand(draft.text, mode: activeMode) else { return false }
            if isRunning, !external, !liveEnabled, let currentTurn, currentTurn !== previous {
                appNotes.preferenceLearning.begin(draft: draft, turn: currentTurn, in: conversations)
            }
        }
        clearSubmittedDraft()
        return true
    }

    let unresolvedIntentPanel = UnresolvedIntentPanel()
    private let isolatedWriter: ExecutionBroker?
    var localWriter: ExecutionBroker? { isolatedWriter ?? ExecutionBroker.shared }

    func reviewUnresolvedDriveIntent() -> Bool {
        if unresolvedIntentPanel.isPresenting {
            unresolvedIntentPanel.reveal()
            return true
        }
        guard !isRunning, !nativeActionPending, grant == nil, !external,
              preferences.effective.driveConsent, let broker = localWriter,
              let review = broker.beginUnresolvedIntentReview() else { return false }

        emergencyStop(reason: "Paused to review an interrupted request")
        let reviewedGeneration = generation
        unresolvedIntentPanel.present(review) { [weak self] inspected in
            guard inspected else {
                broker.cancelUnresolvedIntentReview(review)
                self?.statusLine = "Pip is still paused. A previous change is still uncertain."
                return
            }
            guard let self, self.generation == reviewedGeneration, self.hudVisible != false,
                  self.activeMode == .drive, !self.liveEnabled, !self.isRunning, !self.nativeActionPending,
                  self.grant == nil, !self.external, self.preferences.effective.driveConsent else {
                broker.cancelUnresolvedIntentReview(review)
                return
            }
            do {
                try broker.acknowledgeUnresolvedIntent(review, manuallyInspected: inspected)
                self.settleDraftAfterUnresolvedAcknowledgement(hasBlockingReceipts: broker.hasBlockingReceipts)
            } catch {
                self.statusLine = "Could not acknowledge these receipts. Start a new review."
            }
        }
        return true
    }

    /// Protects an unrelated new typed draft after acknowledging an earlier unresolved write.
    /// Clears only invalidated voice/follow-up/resume/sensitive data and never dispatches automatically.
    func settleDraftAfterUnresolvedAcknowledgement(hasBlockingReceipts: Bool) {
        let trimmed = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let shouldClearText = !RequestGuard.allows(draft.text) ||
            draft.reviewingVoice ||
            draft.pendingTranscript != nil ||
            draft.followUpReview != nil ||
            CommandIntentParser.parse(trimmed) == .resume
        draft.followUpReview = nil
        draft.resetVoiceReview()
        reviewedVoice.reset()
        draft.notice = ""
        if shouldClearText { draft.text = "" }
        if hasBlockingReceipts {
            statusLine = "Changes are still blocked. Start a new review."
        } else {
            let keptDraft = !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let status = keptDraft
                ? "Thanks. Review your request and send it when ready."
                : "Thanks. You can type a new task."
            clearAcknowledgedUncertainty(status: status)
        }
    }

    static let pendingHistoryCheckDraftNotice = "Confirm the pending check above before sending a new request."

    /// Only called after explicit user acknowledgement confirms no blocking receipts remain.
    /// Clears stale uncertainty without ever claiming the interrupted work succeeded.
    func clearAcknowledgedUncertainty(status: String) {
        // A socket history check can settle without the local receipt review.
        if CommandIntentParser.parse(draft.text.trimmingCharacters(in: .whitespacesAndNewlines)) == .resume {
            draft.text = ""
        }
        let status = interruptedCanvas && progressInCurrentConversation ? Self.missingInkMessage : status
        if taskState == .ended(.mayHaveChanged) {
            taskView = TaskView()
        }
        if draft.notice == Self.pendingHistoryCheckDraftNotice {
            draft.notice = ""
        }
        statusLine = status
        companion.transition(to: .idle, text: status)
        overlayController.update(annotations: annotationStore.items, companion: companion)
    }

    func reviewAppNotes() -> AppNotes.Review? {
        guard !isRunning, canSubmitDraft, admitRequest(draft.text), !liveEnabled,
              reviewedWatchSubmission == nil, !conversations.isPrivate else { return nil }
        return appNotes.review(target: foreground(), goal: draft.text, isPrivate: conversations.isPrivate)
    }

    @discardableResult
    func submitDraftWithAppNotes(_ review: AppNotes.Review, selected: Set<UUID>) -> Bool {
        guard canSubmitDraft, admitRequest(draft.text) else { return false }
        if reviewedWatchSubmission != nil { return submitDraft() }
        guard submitCommand(draft.text, mode: .dryRun, notes: (review, selected)) else { return false }
        clearSubmittedDraft()
        return true
    }

    func clearSubmittedDraft() {
        draft.text = ""
        draft.notice = ""
        draft.resetVoiceReview()
        reviewedVoice.reset()
    }

    private func resetConversationContext() {
        clearParagraphAndPoints()
        historyQueryDay = nil
        localMemoryDisplay = nil
        restartRecoveryOffer = nil
        answerProvenance = AnswerProvenance()
        backgroundSchedule = BackgroundSchedule()
        appExperience = AppExperience()
        continuity = nil
        progressID = nil
        discardPausedTask()
        discardedContinuation = false
        progressConversation = nil
        writtenHints.cancel()
        pipWatch.dismiss()
        // Drop the previous brain's last-app shortcut and geometry undo stack too.
        if connection != nil || connectionAttempt != nil { detachSession() }
        else { connectionHealth.reset() }
        invalidateGuidance()
        // The workspace confirms discard before navigation. Never keep an old
        // draft, transcript or handoff around to be restored into another chat.
        contextRevision += 1
        reviewedVoice.reset()
        draft.text = ""
        draft.notice = ""
        draft.resetVoiceReview()
        draft.voice = .idle
        draft.claudeExternalAgent = false
        beginHandoffProgress(goal: "", mode: activeMode)
        targetBundle = nil
        activeEntryID = nil
        modelIntentID = nil
        modelSwitchOffer = nil
        taskView = TaskView()
        statusLine = "Ready"
        companion.transition(to: .idle, text: statusLine)
        appNotes.preferenceLearning.setEnabled(false, in: conversations)
    }

    func beginTurn(goal: String, target: DesktopTarget?, mode: BrainExecutionMode,
                           liveVoice: Bool = false, transientReply: Bool = false, arrivedMs: Double? = nil,
                           deferFeedbackAck: Bool = false) -> Bool {
        if heldParagraph != nil {
            // A parked selection owns a revoked connection and a disarmed detector.
            emergencyStop(reason: "Starting a new request.", interrupted: true)
        } else {
            clearParagraphAndPoints()
        }
        continuity = nil
        guard admitRequest(goal) else { return false }
        answerProvenance = AnswerProvenance()
        taskView = TaskView(request: liveVoice ? "" : goal, app: target?.bundle, started: Date(), state: .looking)
        taskView.requiresFollowUpReview = !liveVoice && draft.followUpReview != nil
        targetBundle = target?.bundle
        let typed = draft.isTypedSubmission(draft.text) &&
            draft.text.trimmingCharacters(in: .whitespacesAndNewlines) == goal
        currentTurn = ConversationTurn(store: conversations, requestID: UUID(), goal: goal,
                                       target: targetBundle, mode: mode, liveVoice: liveVoice,
                                       transientReply: transientReply, typed: typed)
        activeEntryID = currentTurn?.entryID
        modelIntentID = nil
        modelSwitchOffer = nil
        guard currentTurn != nil else {
            taskView.state = .ended(.notPossible("Pip couldn’t start this request."))
            statusLine = conversations.storageError ?? "Couldn’t start this request. Check chat storage or try private mode."
            companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
            return false
        }
        clearStreamingReply()
        if liveVoice { beginSharingForTask() }
        else if !transientReply { replyTurn = ReplyTurn() }
        responseTiming.begin(at: arrivedMs, acknowledged: !deferFeedbackAck)
        return true
    }

    func finishTurn(_ status: ConversationEntry.Status, summary: String, unresolved: Bool = false,
                    notifyProductionE2E: Bool = true) {
        clearStreamingReply()
        let productionTurnID = currentTurn?.entryID
        if agentCursor.lifecycle.state.isActive || agentCursor.isVisible {
            agentCursor.dismiss(.hidden)
        }
        paragraphEdit = nil
        if let paragraph {
            let receipt = paragraph.transfer.reachedDocument ? paragraph.destination?.identity : nil
            clearParagraphAndPoints()
            paragraphReceipt = receipt
            clarifyingParagraph = paragraph.confirmed && paragraph.source.reorder != nil
        }
        editReviews.invalidate()
        pendingApproval = nil
        let active: Bool
        switch taskState {
        case .idle, .ended: active = false
        case .asking, .looking, .working: active = true
        }
        if unresolved || currentTurn?.uncertain == true || currentTurn?.usedAppNotes == true ||
            (status != .completed && status != .preview) {
            continuity = nil
        }
        if currentTurn != nil || active || isRunning || unresolved {
            endTask(status, summary: summary, unresolved: unresolved || currentTurn?.uncertain == true)
        }
        settleLiveAnswer()
        if currentTurn?.usedAppNotes == true || unresolved { modelIntentID = nil }
        currentTurn?.finish(status, summary: summary, unresolved: unresolved)
        if let turn = currentTurn, turn.confirmedDraftDecline, status == .refused, !unresolved, !turn.uncertain {
            pendingDraftCorrection = turn.draftComparison
        }
        currentTurn?.draftComparison = nil
        if let currentTurn { appNotes.preferenceLearning.finish(currentTurn, in: conversations) }
        tracingTextEdit = false
        currentTurn = nil
        if notifyProductionE2E, let productionTurnID {
            productionE2EObserver?(.taskEnded(turnID: productionTurnID, successfulModelTurn: false))
        }
        responseTiming.finish(answered: status != .stopped && status != .interrupted)
    }

    @Published var isRunning: Bool = false {
        didSet {
            if isRunning {
                pendingMotion = nil
                cancelDraftCheck()
                restartRecoveryOffer = nil
                writtenHints.cancel()
                pendingDraftCorrection = nil
            } else { leavePlanOnly() }
        }
    }
    @Published var restartRecoveryOffer: RestartRecoveryOffer?
    @Published var isLiveStreaming: Bool = false
    /// Act is `.drive` and Guide is `.guide`. `.dryRun` lasts for one request that only plans.
    @Published var activeMode: BrainExecutionMode
    /// The user's mode, kept while one request only plans.
    private var modeAfterPlan: BrainExecutionMode?
    /// Injected so tests never depend on this Mac's permissions.
    var accessibilityAllowed: () -> Bool = { true }
    var inputMonitoringAllowed: () -> Bool = { true }
    var microphoneAllowed: () -> Bool = { false }
    @Published var voiceStartFailure: VoiceStartIssue?
    @Published var launchVoiceAttempted = false
    var launchVoiceSuppressed = false
    @Published var requestedSettingsPage: SettingsScreen.Page?
    var liveVoiceQueries = Set<String>()
    @Published var micEnabled = false {
        didSet {
            if micEnabled {
                retireComposer()
                currentTurn?.invalidateDraftComparison()
            } else {
                captureID = nil
                voiceStartupTask?.cancel()
                voiceStartupTask = nil
                liveVoiceEntryID = nil
                liveVoiceQueries.removeAll()
                voiceStartupTarget = nil
            }
        }
    }
    @Published var screenCaptureEnabled = false
    var liveEnabled: Bool { micEnabled || screenCaptureEnabled }
    @Published var taskSteps: [TaskStep] = []
#if DEBUG
    struct SubmissionFixture {
        let connect: @MainActor (LiveSessionController, BrainExecutionMode) throws -> Void
        let observe: @MainActor (LiveSessionController, BrainConnection, DesktopTarget?) async throws -> Void
        var task: Task<Void, Never>?
        var simulatedMicrophone: VoiceRoute?
        var confirmationTimeout: Duration?
    }
    var submissionFixture: SubmissionFixture?
    var didCaptureInk: (() -> Void)?
#endif
    // The refusal survives receipt review even when the helper cannot issue a checkpoint.
    var interruptedCanvas = false
    var discardedContinuation = false
    private(set) var interruptedInk: PartialInkEvidence?
    private weak var interruptedInkSource: LiveExecutionAuthority?
    private var inkExpiry: Task<Void, Never>?

    func discardInterruptedInk(from source: LiveExecutionAuthority? = nil) {
        guard source == nil || source === interruptedInkSource else { return }
        inkExpiry?.cancel()
        inkExpiry = nil
        interruptedInk?.invalidate()
        interruptedInk = nil
        interruptedInkSource = nil
    }

    func captureInterruptedInk(from gate: LiveExecutionAuthority) {
        guard let proof = gate.strokePlan?.takePartialInk() else { return }
        interruptedInk = proof
        interruptedInkSource = gate
#if DEBUG
        didCaptureInk?()
#endif
        let deadline = proof.expires
        inkExpiry = Task { [weak self, weak proof] in
            do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
            guard let proof else { return }
            self?.expireInterruptedInk(proof)
        }
    }

    func expireInterruptedInk(_ proof: PartialInkEvidence, now: ContinuousClock.Instant = .now) {
        guard interruptedInk === proof, now >= proof.expires else { return }
        discardInterruptedInk()
    }

    @Published var drivePause = DrivePause()
    var pausedTask: UUID? { drivePause.id }
    private var lockObserver: AnyCancellable?
    var pauseExpiry: Task<Void, Never>?
    let draftReviewPanel = ApprovalPanel()
    var draftPointer: ApprovalPointer?
    var draftQuestion: DraftCorrectionReview? {
        willSet { draftQuestion?.invalidate() }
    }
    var draftCheckTask: Task<Void, Never>?

    func cancelDraftCheck() {
        draftCheckTask?.cancel()
        draftCheckTask = nil
        draftReviewPanel.withdraw()
        if let question = draftQuestion, draftPointer != nil {
            finishDraftInsertion(question, outcome: .notSent)
        }
        draftQuestion = nil
    }

    var correctionTimeout: Task<Void, Never>?
    @Published var correctionPhase: LiveCorrectionPhase = .idle
    var nativeExecution: Task<Void, Never>?
    var correctionScreenTarget: DesktopTarget?
    var correctionFromText = false
    var resumeLiveMicrophone = false

    // Only replace instructions owned by the discarded pause. A separate
    // warning or reply can already occupy one of the presentation surfaces.
    static func discardedPauseGuidance(_ text: String) -> String? {
        let discarded = "Paused task discarded."
        if text == missingInkMessage || text == missingInkMessage + " Say Stop or Mic off." {
            return discarded + " Check the drawing."
        }
        if text.hasPrefix(missingInkMessage + " A desktop change may have occurred.") {
            return discarded + text.dropFirst(missingInkMessage.count)
        }
        switch text {
        case "Paused. Microphone off. Type Resume to continue.",
             "Paused. Listening for Stop or Mic off. Type Resume to continue.",
             "Paused. " + HUDPresentation.spokenContinueInstructions,
             HUDPresentation.controlsOnlyInstructions, HUDPresentation.spokenContinueInstructions,
             "Paused. Type Resume.", "Paused. Type Resume to continue.",
             "Paused. Say “Canopy, resume” or type Resume.",
             "Change staged. Say “Canopy, resume” or type Resume.",
             "Change staged. Type Resume to continue.",
             "Canopy stopped because you used the app it was working in.",
             "Canopy stopped because you took over.":
            return discarded
        default: return nil
        }
    }

    func discardPausedTask() {
        discardInterruptedInk()
        let discarding = pausedTask != nil || interruptedCanvas
        if listeningWhileTakenOver { setMicrophoneEnabled(false) }
        pauseExpiry?.cancel()
        if discarding {
            discardedContinuation = true
            interruptedCanvas = false
            if let message = Self.discardedPauseGuidance(statusLine) { statusLine = message }
            let oldCaption = overlayController.currentCaption.caption
            if let message = Self.discardedPauseGuidance(companion.statusText) {
                companion.statusText = message
            }
            if Self.discardedPauseGuidance(oldCaption) != nil {
                overlayController.update(annotations: annotationStore.items, companion: companion)
            }
        }
        if pausedTask != nil { taskView.state = .ended(.stopped) }
        drivePause.stop()
        pendingCorrection = nil
        correctionScreenTarget = nil
        taskSteps = []
    }

    func confirmPausedTask() {
        guard showsPausedTaskReview, activeMode == .drive else { return }
        // A click on an older prompt can present the revised placement, never approve it.
        let current = drivePause.placementReview == pendingPlacementReview
        _ = submitCommand("Resume", mode: .drive, notes: nil, confirmedResume: current)
    }

    @Published var pendingCorrectionDraft: LiveCorrectionDraft?
    var pendingCorrection: String? {
        get { pendingCorrectionDraft?.text }
        set { pendingCorrectionDraft = newValue.map { LiveCorrectionDraft(text: $0, voiceDerived: false) } }
    }
    var awaitingCorrection = false

    func settleCorrection(accepted: Bool) {
        guard awaitingCorrection, let replacement = pendingCorrectionDraft else { return }
        awaitingCorrection = false
        pendingCorrectionDraft = nil
        guard !accepted else { return }
        drivePause.stop()
        if draft.text.isEmpty || draft.text.lowercased() == "resume" {
            draft.load(replacement.text, voiceDerived: replacement.voiceDerived)
        }
        if taskState != .ended(.mayHaveChanged) {
            taskView.state = .ended(.needsWholeRequest(pending: replacement.text))
        }
    }
    var progressID: UUID?
    var progressConversation: UUID?
    var progressPrivate = false
    var progressInCurrentConversation: Bool {
        progressConversation == conversations.selectedID && progressPrivate == conversations.isPrivate
    }
    var pendingPlacementReview: DrivePause.PlacementReview? {
        DrivePause.PlacementReview(checkpoint: pausedTask, steps: taskSteps, correction: pendingCorrection)
    }

    var showsPausedTaskReview: Bool {
        drivePause.reviewing && pausedTask != nil && progressInCurrentConversation
    }
    var showsTaskSteps: Bool {
        !taskSteps.isEmpty && progressInCurrentConversation && (isRunning || pausedTask != nil)
    }

    @Published var historyCheck: HistoryCheck?
    var historyExpiry: Task<Void, Never>?
    @Published var checkingHistory: UUID?
    var stoppedWrite: ExecutionBroker.StoppedWrite?
    @Published var statusLine: String = "Ready"
    @Published var spentUSD: Double = 0.0
    // A reconnect after a cap reduction must not reset already charged usage.
    var previousSpendUSD = 0.0
    var committedUSD = 0.0
    var hintReservationsUSD = 0.0
    // A reply check has its own helper. Hold its upper bound until it reports
    // the reservation, even when cancellation has already dismissed the row.
    var replyReservationsUSD = 0.0
    var outsideTaskUSD: Double { hintReservationsUSD + replyReservationsUSD }
    // The helper reports a cap net of reservations at connection time.
    var connectionOffsetUSD = 0.0
    // The charge survives disconnect, but only its originating session can report it.
    var unreportedReservationGeneration: Int?
    var unreportedReservation: Bool { unreportedReservationGeneration != nil }
    var remainingAllowance: Double {
        max(0, min(maxUSD, preferences.effective.maxSpendUSD) - max(spentUSD, committedUSD) - outsideTaskUSD)
    }

    func lowerLimit(to limit: Double) {
        writtenHints.cancel()
        // A reduced limit changes the route, so its new session cannot resume the old one.
        previousSpendUSD = max(previousSpendUSD, spentUSD, committedUSD)
        maxUSD = min(maxUSD, limit)
        if isRunning || liveEnabled || connectionAttempt != nil || connectionState == .connecting {
            emergencyStop(reason: "The spending limit changed. Start a new request to continue.", interrupted: true)
        } else if connection != nil || authority != nil {
            detachSession()
        }
    }
    @Published var maxUSD: Double = 2.0
    @Published var redactionCount: Int = 0
    @Published var connectionState: BrainConnectionState = .disconnected
    let connectionHealth: LiveConnectionHealth

    let plannerCatalog = PlannerModelCatalog()
    let claudeExternalAgent: ClaudeExternalAgentController
    @Published var lastGoalText: String = ""
    @Published var verifiedActions: [ClaudeHandoffActionRecord] = []
    @Published var unresolvedActions: [ClaudeHandoffActionRecord] = []
    private var preferenceObserver: AnyCancellable?
    var preferredPlannerModel: PlannerModelSelection? {
        preferences.effective.preferredPlannerModel.flatMap(PlannerModelSelection.init(providerSpec:))
    }
    var plannerFallback: PlannerModelSelection? {
        preferences.effective.plannerFallback.flatMap(PlannerModelSelection.init(providerSpec:))
    }
    @Published private(set) var connectedProviders: [String] = []

    private(set) var imageProvider: String?
    @Published var checkerCompany: SharingCompany?
    var disclosedChecker: SharingCompany?

    func recordConnectedProviders(_ providers: [String]) {
        imageProvider = providers.first
        if providers.isEmpty { checkerCompany = nil }
        connectedProviders = providers
    }

    func recordActiveProvider(_ provider: String) {
        // Automatic fallback changes the active recipient, never the explicit image route.
        connectedProviders = [provider] + connectedProviders.filter { $0 != provider }
    }

    let preferences: Preferences
    var sharingGate = SharingGate()
    var liveViewUse = LiveViewUse()
    var localPlannerWithdrawn = false
    var localPlannerConnected = false
    var hasPlannerModel: Bool {
        preferredPlannerModel != nil || !preferences.effective.providerChain.isEmpty
    }


    @Published var plannerSwitch = PlannerSwitchState()
    @Published var plannerSelectionError: String?
    @Published var plannerCatalogStatus: String?
    var modelIntentID: UUID?
    @Published var modelSwitchOffer: ModelSwitchOffer?

    let reviewPanel = EditReviewPanel()
    private final class TemporarySettings {
        let name = "Canopy.SessionTests." + UUID().uuidString
        deinit { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
    }

    private let temporarySettings: TemporarySettings?
    let defaults: UserDefaults
    let processManager: BrainProcessManager
    let foreground: @MainActor () -> DesktopTarget?
    var foregroundWindow: @MainActor (String) -> DesktopTarget? = DesktopTarget.foregroundWindow
    let brainRoot: URL?
    let pythonExecutable: String?
    let port: Int
    var connection: BrainConnection?
    @Published private(set) var pipCaptureConfirmed = false
    var windowStream: WindowFrameStream? {
        didSet {
            guard oldValue !== windowStream else { return }
            retireComposer()
            oldValue?.publicationChanged = nil
            let confirmed = windowStream?.hasPublishedFrame == true
            if pipCaptureConfirmed != confirmed { pipCaptureConfirmed = confirmed }
            windowStream?.publicationChanged = { [weak self] confirmed in
                self?.pipCaptureConfirmed = confirmed
            }
        }
    }
    let audio = AudioCaptureStreamer()
    lazy var overlayController = OverlayWindowController(
        target: { [weak self] in
            guard let self else { return nil }
            guard self.guidanceProbeIsCurrent,
                  let executor = self.executor,
                  let target = executor.overlayTarget(background: self.activeMode == .background) else { return nil }
            if self.waitingForLessonClick, let sample = self.lesson?.sample,
               !self.lessonTargetCurrent(sample) { return nil }
            // Scrolling can move a control without moving its window.
            for annotation in self.annotationStore.items {
                if let ref = annotation.elementRef, executor.guidanceFrame(ref: ref) == nil { return nil }
            }
            return target
        },
        invalidateGuidance: { [weak self] in self?.invalidateGuidance() },
        guidePipPortrait: { phase in
            if let motion = PipMotion(phase == .verified ? .finished : .waiting) {
                return AnyView(MovingPip(motion: motion))
            }
            return AnyView(CanopyHUDCloud(activity: .idle))
        }
    )
    let inputDriver = LiveCGEventDriver()
    typealias EscapeHandler = @MainActor (Double?) -> Void
    lazy var registerEscapeMonitor: @MainActor (@escaping EscapeHandler) -> Void = { [weak self] handler in
        guard let self, self.defaults === UserDefaults.standard ||
            Bundle.main.executableURL?.lastPathComponent == "Canopy" else { return }
        self.inputDriver.installDoubleEscapeMonitor(onTriggerWithInputMs: handler)
    }
    private let reviewStop = LiveCGEventDriver()
    let keychain: any SecretStoring

    var annotationStore = AnnotationStore()
    @Published var companion = CompanionModel()
    // nil retains the legacy standalone overlay until a HUD host takes ownership.
    var hudVisible: Bool?
    private(set) var hiddenConversationReplyID: UUID?

    func setHUDVisible(_ visible: Bool) {
        guard hudVisible != visible else { return }
        hudVisible = visible
        overlayController.showsCompanion = false
        if !visible {
            hiddenConversationReplyID = conversations.isPrivate ? nil : activeEntryID
            emergencyStop(reason: "Canopy hidden")
        } else if statusLine == "Canopy hidden" {
            // Keep any warning appended by emergencyStop for an unresolved write.
            statusLine = "Ready"
            companion.transition(to: .idle, text: statusLine)
        }
    }

    func canStart(_ mode: BrainExecutionMode, target: DesktopTarget?) -> Bool {
        guard hudVisible != false else { return false }
        if let refusal = localPlannerRefusal(for: mode) ?? routeRefusal { statusLine = refusal; return false }
        if mode == .drive && !preferences.effective.driveConsent {
            statusLine = "Pip needs your OK to use your pointer and keyboard."
            if !external { taskView = TaskView(blocker: .needsPointer) }
        } else if mode != .dryRun && target == nil {
            statusLine = "Focus a supported app outside Canopy and try again"
        } else {
            return true
        }
        companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
        return false
    }
    var executor: DesktopActionExecutor?
    lazy var guidanceFrame: (Int) -> CGRect? = { [weak self] in self?.executor?.guidanceFrame(ref: $0) }
    lazy var guidanceControl: (Int) -> GroundedGuideControl? = { [weak self] in self?.executor?.guidanceControl(ref: $0) }
    lazy var groundedControlMatches: (Int, GroundedGuideControl) -> Bool = { [weak self] ref, control in
        self?.executor?.matchesGroundedControl(ref: ref, control: control) == true
    }
    var followUpNow: () -> ContinuousClock.Instant = { .now }
    var activeGroundedGuide: (control: GroundedGuideControl, deadline: ContinuousClock.Instant, generation: Int)?
    /// Lightweight click-through agent cursor shown only during Drive actions.
    let agentCursor = CursorOverlay()
    /// Outlives every executor and connection. See ReadContentGate.
    let readGate = ReadContentGate()
    let responseTiming: ResponseTiming
    var authority: LiveExecutionAuthority?
    var takeoverDetector: HumanTakeoverDetector? {
        willSet { if takeoverDetector !== newValue { retireComposer() } }
    }
    @Published var boundTarget: DesktopTarget? {
        didSet {
            if boundTarget == nil || oldValue != boundTarget {
                retireComposer()
                continuity = nil
            }
            if boundTarget != nil { pairedObservationAllowsWindowlessTask = false }
        }
    }
    static func agentCursorState(for kind: String) -> AgentCursorState {
        switch kind {
        case "click", "double_click", "right_click", "reviewed_click", "ax_press", "lesson_press", "select", "menu":
            .click
        case "drag", "reviewed_drag", "move_window":
            .drag
        case "scroll":
            .scroll
        case "type", "ax_set", "press", "shortcut":
            .type
        default:
            .moving
        }
    }

    static func agentCursorPoint(for action: DesktopAction) -> CGPoint? {
        guard let x = action.args.x, let y = action.args.y else { return nil }
        return CGPoint(x: x, y: y)
    }

    func setAgentCursorVisible(_ visible: Bool) {
        agentCursor.setCursorVisible(visible)
    }

    func applyAgentCursorPace(_ pace: CursorSpeedPreset) {
        agentCursor.stepDurationMs = pace.scrollStepDelayMs
        agentCursor.arrivalDurationSeconds = switch pace {
        case .quick: 0.18
        case .standard: 0.38
        case .calm: 0.62
        }
    }

    func showAgentCursor(for action: DesktopAction) {
        let effective = preferences.effective
        guard activeMode == .drive else {
            agentCursor.dismiss(.guideMode)
            return
        }
        guard effective.driveConsent, effective.agentCursorVisible else {
            agentCursor.dismiss(.disabled)
            return
        }
        guard authority?.isActive == true else {
            agentCursor.dismiss(.stopped)
            return
        }
        applyAgentCursorPace(paceForTarget(boundTarget))
        guard let point = Self.agentCursorPoint(for: action) else { return }
        agentCursor.show(
            axPoint: point,
            action: Self.agentCursorState(for: action.kind),
            modeIsDrive: true,
            label: action.kind
        )
    }

    func showAgentCursorBeforeExecute(for action: DesktopAction, reviewGestureInstalled: Bool) {
        guard !reviewGestureInstalled else { return }
        showAgentCursor(for: action)
    }

    func dismissAgentCursorIfNotSent(_ result: DesktopResult) {
        if result.dispatchCertainty == .notSent,
           agentCursor.lifecycle.state.isActive || agentCursor.isVisible {
            agentCursor.dismiss(.hidden)
        }
    }

    var observedBundle: String? { boundTarget?.bundle }

    /// A connection can retain the previous window for Undo. Only the brain's
    /// accepted task owns a current binding. A submitted app is intent only.
    var diagnosticTarget: CanopyDiagnosticTarget {
        guard isRunning else { return .unknown }
        if external || (grant != nil && currentTurn == nil) { return .external }
        guard currentTurn != nil, !nativeActionPending else { return .unknown }
        guard taskStarted else { return targetBundle.map(CanopyDiagnosticTarget.submitted) ?? .unknown }
        guard connectionState == .connected, authority?.isActive == true else { return .unknown }
        return .current(bound: boundTarget, observed: executor?.diagnosticObservation(background: activeMode == .background))
    }

    var targetIsCurrent: Bool {
        guard let boundTarget else { return activeMode == .dryRun }
        return executor?.observedTarget == boundTarget &&
            (worksBehind || foreground() == boundTarget)
    }
    /// The bound window need not be in front. Teaching always needs it there.
    var worksBehind: Bool {
        activeMode == .background || (activeMode == .drive && executor?.worksBehind == true && lesson == nil)
    }
    var connectedMode: BrainExecutionMode?
    var connectionAttempt: Task<Void, Error>?
    var generation = 0 {
        didSet {
            pendingMotion = nil
            activeGroundedGuide = nil
            pendingDraftCorrection = nil
            cancelDraftCheck()
            currentTurn?.draftComparison = nil
            if let preview = memoryMutationPreview {
                memoryMutationPreview = nil
                clearLocalMemoryReply(matching: preview.message)
            }
        }
    }
    @Published var taskStarted = false
    var mediaGeneration = 0
    var screenGeneration = 0
    var observationGeneration = 0 {
        didSet {
            pendingDraftCorrection = nil
            cancelDraftCheck()
        }
    }
    var observationWatch: Task<Void, Never>?
    @Published var nativeActionPending = false
    var handoffRunID = UUID()
    var answerProvenance = AnswerProvenance()
    var handoffMode: BrainExecutionMode?
    var handoffTarget: String?
    var handoffSummary = ""
    private(set) var handoffUsesAppNotes = false
    var canKeepHandoffProgress: Bool { !external && !lastGoalText.isEmpty && !handoffUsesAppNotes }

    func beginHandoffProgress(goal: String, mode: BrainExecutionMode) {
        appNotes.clearTaskNotice()
        handoffUsesAppNotes = false
        handoffRunID = UUID()
        lastGoalText = goal
        handoffMode = mode
        handoffTarget = nil
        handoffSummary = ""
        verifiedActions = []
        unresolvedActions = []
    }

    func markAppNotesAttached(to turn: ConversationTurn?, appName: String) {
        turn?.useAppNotes(for: appName, revision: appNotes.revision)
        handoffUsesAppNotes = true
        handoffSummary = ""
        verifiedActions = []
        unresolvedActions = []
    }

    func markAppNotesBypassed() {
        guard currentTurn?.usedAppNotes == true else { return }
        currentTurn?.discardAppNotesMarker()
        appNotes.finishWithoutUsingNotes()
        handoffUsesAppNotes = false
    }

    func handoffDetail(_ raw: String) -> String {
        let filtered = PromptInjectionFilter().sanitizeUntrusted(raw)
        return filtered.detectedInjection ? "[untrusted content omitted]" : String(filtered.sanitizedText.prefix(320))
    }
    /// The picture the current plan is based on. Every path that ends a plan clears it,
    /// which also ends the delivery of later pictures.
    var frameProbe: WindowPlanProbe? {
        didSet {
            guard frameProbe == nil else { return }
            inspectionOnly = nil
            recoveredObservation = false
            visionPump?.stop()
            visionPump = nil
        }
    }
    var inspectionOnly: InspectionIdentity?
    var recoveredObservation = false
    var visionPump: VisionFramePump?
    var latestSelectedLocalFrame: NativeObservationIdentity?
    var selectedLocalFrameCount = 0
    var lastLocalObservationRejection: CaptureInvalidationReason?
    var onLocalFrameSelected: (@MainActor (NativeObservationIdentity) -> Void)?
    var continuousVision = false
    /// The next Accessibility refresh replaces a picture, so it needs a new one.
    var refreshNeedsPicture = false
    var eventLoopTask: Task<Void, Never>?
    var goalPort: LocalGoalPort?
    let pairedObservationConsent = PairedObservationConsent()
    var pairedObservationSteps: [PairedObservationPayload.Step] = []
    // Set at admission for a targetless dry run. Any binding ends the exception.
    var pairedObservationAllowsWindowlessTask = false
    @Published var pairedObservationWindow: PairedObservationWindow?
    let staticMCPPairs: Set<String>

    init(defaults: UserDefaults = .standard,
         foreground: @escaping @MainActor () -> DesktopTarget? = DesktopTarget.foreground,
         processManager: BrainProcessManager = BrainProcessManager(),
         brainRoot: URL? = nil, pythonExecutable: String? = nil, port: Int = 8765,
         conversations: ConversationStore? = nil, preferences: Preferences? = nil,
         voiceChoice: VoiceChoice? = nil, isolatedWriter: ExecutionBroker? = nil,
         appNotes: AppNotes? = nil, isolatedKeys: InMemorySecretStore? = nil,
         modelExists: @escaping (String) -> Bool = { _ in true }) {
        // SwiftPM tests and synthetic sessions never open or recover the real archive.
        let production = defaults === UserDefaults.standard && Bundle.main.executableURL?.lastPathComponent == "Canopy"
        self.isolatedWriter = production ? nil : isolatedWriter
        let temporary = !production && defaults === UserDefaults.standard ? TemporarySettings() : nil
        self.temporarySettings = temporary
        // Set here, not inline: Swift 6.1 (Xcode 16.4) can crash on an inline value
        // whose default arguments run on the main actor.
        pipWatch = PipWatchController()
        responseTiming = ResponseTiming()
        connectionHealth = LiveConnectionHealth()
        let defaults = temporary.map { UserDefaults(suiteName: $0.name)! } ?? defaults
        let store = preferences ?? Preferences(defaults: defaults, modelExists: modelExists)
        self.preferences = store
        self.activeMode = store.value.lastMode == BrainExecutionMode.guide.rawValue ? .guide : Self.act(store)
        self.conversations = conversations ?? ConversationStore(inMemory: !production)
        self.appNotes = appNotes ?? AppNotes(storage: production
            ? KeychainStore(service: "com.canopy.app-notes")
            : InMemorySecretStore())
        self.defaults = defaults
        self.claudeSDKSelected = defaults.bool(forKey: "canopy.claudeSDKSelected")
        self.claudeExternalAgent = ClaudeExternalAgentController(defaults: defaults)
        self.voiceChoice = voiceChoice ?? VoiceChoice(defaults: defaults)
        self.foreground = foreground
        self.processManager = processManager
        self.brainRoot = brainRoot
        self.pythonExecutable = pythonExecutable
        self.port = port
        self.keychain = production ? KeychainStore() : (isolatedKeys ?? InMemorySecretStore())
        if production {
            microphoneAllowed = { PermissionManager.currentSnapshot().microphone }
            accessibilityAllowed = { PermissionManager.currentSnapshot().accessibility }
            inputMonitoringAllowed = { PermissionManager.currentSnapshot().inputMonitoring }
        }
        self.maxUSD = store.value.maxSpendUSD
        let configuredPairs = production ? ProcessInfo.processInfo.environment["CANOPY_MCP_PAIRS"]
            .map { Set($0.split(separator: ",").map(String.init)) } ?? [] : []
        self.staticMCPPairs = configuredPairs
        // Published delivers the new value before replacing the old one.
        preferenceObserver = store.$value.dropFirst().sink { [weak self] next in
            guard let self else { return }
            let old = self.preferences.value
            if self.localPlannerSettingsChanged(from: old, to: next) {
                self.plannerPrivacyChanged()
            }
            if next.maxSpendUSD < old.maxSpendUSD {
                self.lowerLimit(to: next.maxSpendUSD)
            } else if (old.confirmations && !next.confirmations) || (!old.localOnly && next.localOnly) || (old.driveConsent && !next.driveConsent) ||
                (old.subscriptionAllowCloud && !next.subscriptionAllowCloud) {
                self.plannerPrivacyChanged()
            }
            self.savedSharingWillChange(from: old.sharing, to: next.sharing)
            self.objectWillChange.send()
        }
        draft.onRequestRefused = { [weak self] in self?.retireRejectedDraftCorrection($0) }
        self.voiceChoice.beforeChange = { [weak self] in
            guard let self else { return }
            if self.micEnabled { self.emergencyStop(reason: "Voice selection changed") }
            if self.reviewedVoice.isActive { self.reviewedVoice.stop() }
        }
        reviewedVoice.identifyPointer = { [weak self] pointer in
            guard let self, self.activeMode == .drive, self.preferences.effective.driveConsent,
                  !self.external, let target = self.foreground(), pointer.pid == target.pid else { return nil }
            return SpokenPoint.Identity.capture(pointer.point, in: target)
        }
        reviewedVoice.resolve = { [weak self] in self?.voiceChoice.reviewed }
        reviewedVoice.selectedMicrophoneUID = { [weak self] in self?.voiceChoice.selectedMicrophoneUID }
        reviewedVoice.onEnd = { [weak self] in self?.reviewStop.removeEscapeMonitors() }
        reviewedVoice.contextGuard = { [weak self] in
            guard let self else { return { false } }
            if production {
                self.reviewStop.installDoubleEscapeMonitor { [weak self] in
                    self?.reviewedVoice.stop()
                }
            }
            let generation = self.generation
            let draftRevision = self.draft.revision
            let target = self.foreground()
            return { [weak self] in
                guard let self else { return false }
                return generation == self.generation && draftRevision == self.draft.revision &&
                    !self.isRunning && !self.liveEnabled && self.draft.pendingTranscript == nil &&
                    self.hudVisible != false && self.foreground() == target
            }
        }
        self.conversations.beforePrivateMode = { [weak self] in
            if self?.heldParagraph != nil { self?.emergencyStop(reason: "Stopped") }
        }
        self.conversations.canChangeSelection = { [weak self] in
            guard let self else { return true }
            return !self.isRunning && !self.nativeActionPending && !self.liveEnabled && !self.reviewedVoice.isActive
        }
        lockObserver = DistributedNotificationCenter.default()
            .publisher(for: Notification.Name("com.apple.screenIsLocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.emergencyStop(reason: "Screen locked")
            }
        self.conversations.onSelectionChange = { [weak self] in self?.resetConversationContext() }
        provenanceReloadObserver = self.conversations.didReplaceSelectionOnReload.sink { [weak self] in
            self?.answerProvenance = AnswerProvenance()
        }
        if !configuredPairs.isEmpty {
            do {
                let port = try ensureGoalPort()
                try port.listen()
            } catch {
                statusLine = "Paired clients unavailable"
            }
        }
    }

    // A changed selection requires a fresh helper even if the user switches
    // back before the next request and the original arguments match.
    @Published var claudeSDKSelected = false
    var requiresFreshSetupPlan = false

    var grant: ExecutionBroker.Grant? {
        willSet { if newValue != nil { retireComposer() } }
    }
    var external = false

    func selectMode(_ mode: BrainExecutionMode) {
        // A request that only planned can leave its own connection behind.
        guard mode != activeMode || (connectedMode != nil && connectedMode != mode) else { return }
        let previousMode = activeMode
        let priorGeneration = generation
        let carryGroundedGuide =
            draft.followUpReview?.groundedGuide != nil
            && draft.followUpReview?.invalidated == false
            && draft.followUpReview?.groundedGeneration == priorGeneration
            && ((previousMode == .guide && (mode == .drive || mode == .background))
                || (previousMode == .background && mode == .drive))
        emergencyStop(reason: "Changing mode")
        if carryGroundedGuide {
            draft.followUpReview?.groundedGeneration = generation
        } else if draft.followUpReview?.groundedGuide != nil {
            draft.followUpReview?.invalidated = true
        }
        if mode == .dryRun { enterPlanOnly() } else { activeMode = mode }
        if taskView.blocker == .needsPointer { taskView.blocker = nil }
    }

    /// The user's own choice in a mode control. Only this is remembered.
    func chooseMode(_ mode: PipMode, openPip: () -> Void) {
        if mode == .watch {
            if isRunning || liveEnabled || nativeActionPending || grant != nil {
                emergencyStop(reason: "Stopped to switch to Watch")
            }
            if draft.followUpReview?.groundedGuide != nil {
                draft.followUpReview?.invalidated = true
            }
            if taskView.blocker == .needsPointer {
                taskView.blocker = nil
                if companion.outcome == .blocked {
                    statusLine = "Ready"
                    companion.transition(to: .idle, text: statusLine)
                }
            }
            invalidateGuidance()
            pipWatch.prepare(pipWatchTarget())
            return openPip()
        }
        pipWatch.dismiss()
        selectMode(mode == .guide ? .guide : Self.act(preferences))
        let picked: BrainExecutionMode = mode == .guide ? .guide : .drive
        if preferences.value.lastMode != picked.rawValue {
            // An unsaved starting mode is not worth an error. This session still uses it.
            preferences.update { $0.lastMode = picked.rawValue }
        }
    }

    /// How Act works now. Without the pointer Pip works only inside the app the user chose.
    /// Until the user has answered, Act stays the mode that asks.
    private static func act(_ preferences: Preferences) -> BrainExecutionMode {
        !preferences.effective.driveConsent && preferences.value.pointerAnswered == true ? .background : .drive
    }

    /// The pointer switch in Settings can change between two tasks.
    func followPointerChoice() {
        guard !isRunning, !liveEnabled else { return }
        let next = Self.act(preferences)
        if (activeMode == .drive && next == .background) ||
            (activeMode == .background && preferences.effective.driveConsent) { selectMode(next) }
    }

    /// What every mode control shows. Watch is on only while its picker or a watch is open.
    var chosenMode: PipMode {
        if pipWatch.phase != .closed { return .watch }
        return (modeAfterPlan ?? activeMode) == .guide ? .guide : .act
    }

    /// Runs the next request without changing anything, then returns to the user's mode.
    func enterPlanOnly() {
        guard activeMode != .dryRun else { return }
        modeAfterPlan = activeMode
        activeMode = .dryRun
    }

    func leavePlanOnly() {
        guard let mode = modeAfterPlan else { return }
        modeAfterPlan = nil
        if activeMode == .dryRun { activeMode = mode }
    }

    /// Checked before a typed request leaves the field, so nothing starts and the text stays.
    func canBeginTyped() -> Bool {
        followPointerChoice()
        guard !isRunning, activeMode != .dryRun else { return true }
        let blocker: Blocker
        let blockedLine: String
        if !accessibilityAllowed() {
            blocker = .noAccessibility
            blockedLine = "Pip needs Accessibility before it can act."
        } else if activeMode == .drive, !preferences.effective.driveConsent {
            blocker = .needsPointer
            blockedLine = "Pip needs your OK to use your pointer and keyboard."
        } else if activeMode == .drive, !inputMonitoringAllowed() {
            blocker = .noInputMonitoring
            blockedLine = "Pip needs Input Monitoring before it can start."
        } else {
            return true
        }
        if pausedTask == nil { taskView = TaskView(blocker: blocker) } else { taskView.blocker = blocker }
        statusLine = blockedLine
        companion.finishTask(status: "blocked", text: blockedLine, listening: isLiveStreaming)
        return false
    }

    /// The user pressed Allow on the question. Nothing else may call this.
    func allowPointer() -> Bool {
        guard taskView.blocker == .needsPointer else { return false }
        guard preferences.update({ $0.driveConsent = true; $0.pointerAnswered = true }) else {
            statusLine = "Canopy couldn’t save your choice. Nothing was changed."
            companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
            return false
        }
        taskView.blocker = nil
        statusLine = "Ready"
        companion.transition(to: .idle, text: statusLine)
        return true
    }

    /// Not now is remembered, so Pip asks once. It never turns the pointer on.
    func declinePointer() {
        guard taskView.blocker == .needsPointer else { return }
        guard preferences.update({ $0.pointerAnswered = true }) else {
            statusLine = "Canopy couldn’t save your choice. Nothing was changed."
            companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
            return
        }
        taskView.blocker = nil
        followPointerChoice()
        statusLine = "Ready"
        companion.transition(to: .idle, text: statusLine)
    }

    // MARK: - Interactive teaching

    @Published var lesson: PhotoshopLesson?
    var lessonTurn: LessonEvent.Start?
    var lessonResume: LessonSample?
    @Published var lessonHandoffRequested = false
    var lessonMouse: Any?
    var lessonWatch: Task<Void, Never>?
    var lessonRevision: UUID?
    var lessonDeadline: Task<Void, Never>?
    @Published var lessonControlPending = false
    static func locateRepoRoot() -> URL? {
        let parent = Bundle.main.bundleURL.deletingLastPathComponent()
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let roots = [Bundle.main.resourceURL, parent, parent.deletingLastPathComponent(), cwd]
        for root in roots.compactMap({ $0 }) {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("brain/src/canopy_brain/cli.py").path) {
                return root
            }
        }
        return nil
    }
}

#if DEBUG
extension LiveSessionController {
    func seedPausedRequestForTesting(_ id: UUID, steps: [TaskStep], correction: String?) {
        drivePause.hold(id)
        progressConversation = conversations.selectedID
        progressPrivate = conversations.isPrivate
        taskSteps = steps
        pendingCorrection = correction
    }
}
#endif
