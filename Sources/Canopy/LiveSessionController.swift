import AppKit
import Combine
import CryptoKit
import CanopyBrainClient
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
    let pipWatch = PipWatchController()
    let writtenHints = WrittenHintController()

    var writtenHintsAllowed: Bool {
        let cap = defaults.double(forKey: "canopy.maxSpendUSD")
        return canRecord && lesson == nil && lessonResume == nil && !external &&
            !conversations.isPrivate && !plannerLocalOnly &&
            !requiresFreshSetupPlan && cap.isFinite && cap > 0
    }

    func requestWrittenHint(_ question: String, request: UUID) async throws -> String {
        guard writtenHintsAllowed, await processManager.isRunning,
              let plan = await processManager.activePlan, !plan.localOnly, plan.isLoopbackHost,
              let token = await processManager.ownerToken, plan.maxSpendUSD.isFinite, plan.maxSpendUSD > 0
        else { throw CancellationError() }
        let cap = min(0.25, plan.maxSpendUSD, defaults.double(forKey: "canopy.maxSpendUSD"))
        let client = BrainConnection(url: plan.websocketURL, ownerToken: token)
        return try await client.googleWrittenHint(question: question, cap: cap) { [weak self] in
            guard let self else { return false }
            return self.writtenHints.request == request && self.writtenHintsAllowed &&
                self.defaults.double(forKey: "canopy.maxSpendUSD") >= cap
        }
    }

    func pipWatchTarget() -> DesktopTarget? {
        guard canRecord, activeMode != .dryRun, !conversations.isPrivate else { return nil }
        return foreground()
    }

    let draft = GoalDraft()
    let conversations: ConversationStore
    let appNotes: AppNotes
    let reviewedVoice = VoiceSession()
    let voiceChoice: VoiceChoice
    private var requestedVoice: VoiceRoute?
    @Published private(set) var voiceDraftReview = VoiceDraftReview()
    private var voiceDraftBinding: VoiceDraftBinding?
    private var removeVoiceDraftFocus: (() -> Void)?
    private var voiceDraftActivationObserver: NSObjectProtocol?
    private static let voiceDraftPrompt = "Review the voice suggestion or type your request."
    private static let voiceDraftRetry = "I couldn’t verify the words. Repeat after “Canopy” or type your request."
    private var interruptedEdit: InterruptedEdit?
    private var voiceWatch: Task<Void, Never>?
    private var lastAudio = ContinuousClock.now
    var confirmedVoice: VoiceRoute? { isLiveStreaming ? requestedVoice : nil }
    var workspaceRecording = false
    private let inputMonitor = VoiceInputDeviceMonitor()
    private var currentTurn: ConversationTurn?
    private var editReviews = EditReviewAdmission()
    @Published private(set) var textEditFirstFailure: String?
    private var tracingTextEdit = false
    private static let textEditLog = Logger(subsystem: "dev.canopy.Canopy", category: "TextEditEntry")
    @Published private(set) var activeEntryID: UUID?
    @Published private(set) var pendingApproval: String?
    @Published private(set) var targetBundle: String?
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
        return !nativeActionPending &&
            !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            (voiceDraftReview.stage != .editing || VoiceDraftCommand(draft: draft.text) != nil) &&
            (!isRunning || PhotoshopLesson.acceptsTypedHandoff(draft.text, waitingForClick: canHandoffLesson))
    }

    enum WatchSubmission: Equatable {
        case stopAll, stopWatch
        case explain(String)
        case offer(PipWatchKind, PipWatchNotification, PipWatchLanguage)

        static func classify(_ text: String, mode: BrainExecutionMode,
                             enabled: Bool = PipWatchIntent.isEnabled) -> Self? {
            switch PipWatchIntent.reviewed(text, enabled: true) {
            case .globalStop: return .stopAll
            case .stopWatching: return .stopWatch
            case .propose where mode == .dryRun, .clarify where mode == .dryRun:
                return .explain("Choose an active mode, then use the Watch picker to review and start watching.")
            case .propose where !enabled, .clarify where !enabled:
                return .explain("Use the Watch picker to choose a job and start watching.")
            case .propose(let kind, let notification, let language):
                return .offer(kind, notification, language)
            case .clarify:
                return .explain("Which visible export, build, upload, render or download should I watch?")
            case nil: return nil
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
    func submitDraft() -> Bool {
        guard canSubmitDraft else { return false }
        if reviewedWatchSubmission == nil, activeMode == .drive, reviewUnresolvedDriveIntent() { return false }
        if voiceDraftReview.stage == .editing {
            guard let command = VoiceDraftCommand(draft: draft.text),
                  let binding = currentVoiceDraftBinding(recheckPrivacy: true),
                  voiceDraftReview.isCurrent(now: .now) else {
                discardVoiceDraft()
                return false
            }
            guard submitCommand(command.text, mode: activeMode, notes: nil, requiredReviewTarget: binding.target)
            else { return false }
        } else {
            guard sendCommand(draft.text, mode: activeMode) else { return false }
        }
        clearSubmittedDraft()
        return true
    }

    private let unresolvedIntentPanel = UnresolvedIntentPanel()

    private func reviewUnresolvedDriveIntent() -> Bool {
        if unresolvedIntentPanel.isPresenting {
            unresolvedIntentPanel.reveal()
            return true
        }
        guard !isRunning, !nativeActionPending, grant == nil, !external,
              defaults.bool(forKey: "canopy.driveConsent"), let broker = ExecutionBroker.shared,
              let review = broker.beginUnresolvedIntentReview() else { return false }

        emergencyStop(reason: "Drive paused for interrupted request review")
        let reviewedGeneration = generation
        unresolvedIntentPanel.present(review) { [weak self] inspected in
            guard inspected else {
                broker.cancelUnresolvedIntentReview(review)
                self?.statusLine = "Drive remains paused. A previous change is still uncertain."
                return
            }
            guard let self, self.generation == reviewedGeneration, self.hudVisible != false,
                  self.activeMode == .drive, !self.liveEnabled, !self.isRunning, !self.nativeActionPending,
                  self.grant == nil, !self.external, self.defaults.bool(forKey: "canopy.driveConsent") else {
                broker.cancelUnresolvedIntentReview(review)
                return
            }
            do {
                try broker.acknowledgeUnresolvedIntent(review, manuallyInspected: inspected)
                self.clearSubmittedDraft()
                self.statusLine = "Uncertainty acknowledged. Enter a new Drive request."
            } catch {
                self.statusLine = "Could not acknowledge these receipts. Start a new review."
            }
        }
        return true
    }

    func reviewAppNotes() -> AppNotes.Review? {
        guard activeMode == .dryRun, !isRunning, canSubmitDraft, !liveEnabled,
              reviewedWatchSubmission == nil, !conversations.isPrivate else { return nil }
        return appNotes.review(target: foreground(), goal: draft.text, isPrivate: conversations.isPrivate)
    }

    @discardableResult
    func submitDraftWithAppNotes(_ review: AppNotes.Review, selected: Set<UUID>) -> Bool {
        guard canSubmitDraft else { return false }
        if reviewedWatchSubmission != nil { return submitDraft() }
        guard submitCommand(draft.text, mode: activeMode, notes: (review, selected)) else { return false }
        clearSubmittedDraft()
        return true
    }

    private func clearSubmittedDraft() {
        draft.text = ""
        draft.notice = ""
        draft.resetVoiceReview()
        reviewedVoice.reset()
    }

    private func resetConversationContext() {
        progressID = nil
        discardPausedTask()
        progressConversation = nil
        writtenHints.cancel()
        pipWatch.dismiss()
        // Drop the previous brain's last-app shortcut and geometry undo stack too.
        if connection != nil { detachSession() }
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
        statusLine = "Ready"
        companion.transition(to: .idle, text: statusLine)
    }

    private func beginTurn(goal: String, target: DesktopTarget?, mode: BrainExecutionMode,
                           liveVoice: Bool = false, transientReply: Bool = false) -> Bool {
        targetBundle = target?.bundle
        currentTurn = ConversationTurn(store: conversations, requestID: UUID(), goal: goal,
                                       target: targetBundle, mode: mode, liveVoice: liveVoice, transientReply: transientReply)
        activeEntryID = currentTurn?.entryID
        guard currentTurn != nil else {
            statusLine = conversations.storageError ?? "Couldn’t start this request. Check chat storage or try private mode."
            companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
            return false
        }
        return true
    }

    private func finishTurn(_ status: ConversationEntry.Status, summary: String, unresolved: Bool = false) {
        editReviews.invalidate()
        pendingApproval = nil
        currentTurn?.finish(status, summary: summary, unresolved: unresolved)
        tracingTextEdit = false
        currentTurn = nil
    }

    @Published var isRunning: Bool = false { didSet { if isRunning { writtenHints.cancel() } } }
    @Published var isLiveStreaming: Bool = false
    @Published private(set) var activeMode: BrainExecutionMode = .dryRun
    @Published private(set) var micEnabled = false
    @Published private(set) var screenCaptureEnabled = false
    var liveEnabled: Bool { micEnabled || screenCaptureEnabled }
    @Published private(set) var taskSteps: [TaskStep] = []
    @Published private(set) var drivePause = DrivePause()
    var pausedTask: UUID? { drivePause.id }
    private var lockObserver: AnyCancellable?
    private var pauseExpiry: Task<Void, Never>?

    func discardPausedTask() {
        pauseExpiry?.cancel()
        drivePause.stop()
        pendingCorrection = nil
        taskSteps = []
    }

    func confirmPausedTask() {
        guard drivePause.reviewing, activeMode == .drive else { return }
        _ = submitCommand("Resume", mode: .drive, notes: nil, confirmedResume: true)
    }

    @Published private(set) var pendingCorrection: String?
    private var progressID: UUID?
    private var progressConversation: UUID?
    private var progressPrivate = false
    var showsTaskSteps: Bool {
        !taskSteps.isEmpty && progressConversation == conversations.selectedID &&
            progressPrivate == conversations.isPrivate && (isRunning || pausedTask != nil)
    }

    @Published var statusLine: String = "Ready"
    @Published var spentUSD: Double = 0.0
    @Published var maxUSD: Double = 2.0
    @Published var redactionCount: Int = 0
    @Published var connectionState: BrainConnectionState = .disconnected

    let plannerCatalog = PlannerModelCatalog()
    let claudeExternalAgent = ClaudeExternalAgentController()
    @Published private(set) var lastGoalText: String = ""
    @Published private(set) var verifiedActions: [ClaudeHandoffActionRecord] = []
    @Published private(set) var unresolvedActions: [ClaudeHandoffActionRecord] = []
    @Published private(set) var preferredPlannerModel: PlannerModelSelection?
    @Published private(set) var plannerFallback: PlannerModelSelection?
    @Published private var connectedProviders: [String] = []

    var usesDemoPlanner: Bool {
        if let first = connectedProviders.first { return first.hasPrefix("fake:") }
        if !external, defaults.string(forKey: "canopy.integrationMode") != BrainIntegrationMode.externalAgentUsesCanopy.rawValue,
           let preferredPlannerModel { return preferredPlannerModel.routeID == "fake" }
        let chain = defaults.string(forKey: "canopy.providerChain") ?? "fake:demo"
        return chain.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("fake:")
    }
    @Published private var plannerSwitch = PlannerSwitchState()
    @Published private var plannerSelectionError: String?
    @Published private(set) var plannerCatalogStatus: String?
    private var plannerSwitchSupported = false

    private let reviewPanel = EditReviewPanel()
    private let defaults: UserDefaults
    private let processManager: BrainProcessManager
    private let foreground: @MainActor () -> DesktopTarget?
    private let brainRoot: URL?
    private let pythonExecutable: String?
    private let port: Int
    private var connection: BrainConnection?
    private var windowStream: WindowFrameStream?
    private let audio = AudioCaptureStreamer()
    private lazy var overlayController = OverlayWindowController(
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
    private let inputDriver = LiveCGEventDriver()
    private let reviewStop = LiveCGEventDriver()
    private let keychain: any SecretStoring

    private var annotationStore = AnnotationStore()
    @Published private(set) var companion = CompanionModel()
    // nil retains the legacy standalone overlay until a HUD host takes ownership.
    private var hudVisible: Bool?

    func setHUDVisible(_ visible: Bool) {
        guard hudVisible != visible else { return }
        hudVisible = visible
        overlayController.showsCompanion = false
        if !visible {
            emergencyStop(reason: "Canopy hidden")
        } else if statusLine == "Canopy hidden" {
            // Keep any warning appended by emergencyStop for an unresolved write.
            statusLine = "Ready"
            companion.transition(to: .idle, text: statusLine)
        }
    }

    private func canStart(_ mode: BrainExecutionMode, target: DesktopTarget?) -> Bool {
        guard hudVisible != false else { return false }
        if mode == .drive && !defaults.bool(forKey: "canopy.driveConsent") {
            statusLine = "Drive consent is required in Settings"
        } else if mode != .dryRun && target == nil {
            statusLine = "Focus a supported app outside Canopy and try again"
        } else {
            return true
        }
        companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
        return false
    }
    private var executor: DesktopActionExecutor?
    private var authority: LiveExecutionAuthority?
    private var takeoverDetector: HumanTakeoverDetector?
    @Published private var boundTarget: DesktopTarget?
    private var observedBundle: String? { boundTarget?.bundle }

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

    private var targetIsCurrent: Bool {
        guard let boundTarget else { return activeMode == .dryRun }
        return executor?.observedTarget == boundTarget &&
            (activeMode == .background || foreground() == boundTarget)
    }
    private var connectedMode: BrainExecutionMode?
    private var connectionAttempt: Task<Void, Error>?
    private var generation = 0
    @Published private var taskStarted = false
    private var mediaGeneration = 0
    private var screenGeneration = 0
    private var observationGeneration = 0
    private var observationWatch: Task<Void, Never>?
    @Published private var nativeActionPending = false
    private var handoffRunID = UUID()
    private var handoffMode: BrainExecutionMode?
    private var handoffTarget: String?
    private var handoffSummary = ""

    func beginHandoffProgress(goal: String, mode: BrainExecutionMode) {
        handoffRunID = UUID()
        lastGoalText = goal
        handoffMode = mode
        handoffTarget = nil
        handoffSummary = ""
        verifiedActions = []
        unresolvedActions = []
    }

    private func handoffDetail(_ raw: String) -> String {
        let filtered = PromptInjectionFilter().sanitizeUntrusted(raw)
        return filtered.detectedInjection ? "[untrusted content omitted]" : String(filtered.sanitizedText.prefix(320))
    }
    private var frameProbe: WindowPlanProbe?
    private var eventLoopTask: Task<Void, Never>?
    private var goalPort: LocalGoalPort?
    private let staticMCPPairs: Set<String>

    init(defaults: UserDefaults = .standard,
         foreground: @escaping @MainActor () -> DesktopTarget? = DesktopTarget.foreground,
         processManager: BrainProcessManager = BrainProcessManager(),
         brainRoot: URL? = nil, pythonExecutable: String? = nil, port: Int = 8765,
         conversations: ConversationStore? = nil) {
        // SwiftPM tests and synthetic sessions never open or recover the real archive.
        let production = defaults === UserDefaults.standard && Bundle.main.executableURL?.lastPathComponent == "Canopy"
        self.conversations = conversations ?? ConversationStore(inMemory: !production)
        self.appNotes = AppNotes(storage: production
            ? KeychainStore(service: "com.canopy.app-notes")
            : InMemorySecretStore())
        self.defaults = defaults
        voiceChoice = VoiceChoice(defaults: defaults)
        self.foreground = foreground
        self.processManager = processManager
        self.brainRoot = brainRoot
        self.pythonExecutable = pythonExecutable
        self.port = port
        self.keychain = defaults === UserDefaults.standard ? KeychainStore() : InMemorySecretStore()
        preferredPlannerModel = defaults.string(forKey: "canopy.preferredPlannerModel")
            .flatMap(PlannerModelSelection.init(providerSpec:))
        plannerFallback = defaults.string(forKey: "canopy.plannerFallback")
            .flatMap(PlannerModelSelection.init(providerSpec:))
        let savedCap = defaults.double(forKey: "canopy.maxSpendUSD")
        if savedCap > 0 { self.maxUSD = savedCap }
        let configuredPairs = defaults === UserDefaults.standard ? ProcessInfo.processInfo.environment["CANOPY_MCP_PAIRS"]
            .map { Set($0.split(separator: ",").map(String.init)) } ?? [] : []
        self.staticMCPPairs = configuredPairs
        voiceChoice.beforeChange = { [weak self] in
            guard let self else { return }
            if self.micEnabled { self.emergencyStop(reason: "Voice selection changed") }
            if self.reviewedVoice.isActive { self.reviewedVoice.stop() }
        }
        reviewedVoice.resolve = { [weak self] in self?.voiceChoice.reviewed }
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
        if !configuredPairs.isEmpty {
            do {
                let port = try ensureGoalPort()
                try port.listen()
            } catch {
                statusLine = "Paired clients unavailable"
            }
        }
    }

    private func ensureGoalPort() throws -> LocalGoalPort {
        if let goalPort { return goalPort }
        guard let owner = ExecutionBroker.shared else { throw ExecutionBroker.Failure.unavailable }
        let port = LocalGoalPort(
            owner: owner,
            pairs: staticMCPPairs,
            available: { [weak self] in
                guard let self else { return false }
                return self.canRecord
            },
            submit: { [weak self] grant, text in
                guard let self else {
                    owner.finish(grant, stopped: true)
                    return
                }
                self.confirmExternal(grant, text: text)
            },
            cancel: { [weak self] id in
                guard let self, self.grant?.id == id else { return }
                if self.external { self.emergencyStop(reason: "Client cancelled") }
                else { self.declineExternal() }
            }
        )
        goalPort = port
        return port
    }

    func issueScopedMCPToken() throws -> String {
        let port = try ensureGoalPort()
        let token = LocalGoalPort.generateScopedToken()
        guard port.registerScopedToken(token) else { throw ExecutionBroker.Failure.unavailable }
        do {
            try port.listen()
        } catch {
            port.revokeScopedToken(token)
            throw error
        }
        return token
    }

    func revokeScopedMCPToken(_ token: String) {
        goalPort?.revokeScopedToken(token)
    }

    func buildHandoffPackage(
        draftGoal: String,
        mcpAttached: Bool,
        mcpStatus: ClaudeExternalMCPReport?
    ) -> ClaudeHandoffPackage? {
        let draftTrimmed = draftGoal.trimmingCharacters(in: .whitespacesAndNewlines)
        let goal = !draftTrimmed.isEmpty ? draftTrimmed : lastGoalText
        guard !goal.isEmpty, !isRunning, !nativeActionPending, !liveEnabled else { return nil }
        let sameRun = goal == lastGoalText
        // Stable across sheet redraws, distinct for a new task or different draft.
        let id = SHA256.hash(data: Data((handoffRunID.uuidString + goal).utf8))
            .map { String(format: "%02x", $0) }.joined()
        return ClaudeHandoffPackage(
            handoffID: id,
            goal: goal,
            mode: sameRun ? (handoffMode ?? activeMode).rawValue : activeMode.rawValue,
            targetApp: sameRun ? handoffTarget : nil,
            progressSummary: sameRun ? handoffSummary : "",
            verifiedActions: sameRun ? verifiedActions : [],
            unresolvedActions: sameRun ? unresolvedActions : [],
            mcpAttached: mcpAttached,
            mcpStatus: mcpStatus
        )
    }

    var plannerModelTitle: String {
        if plannerSwitch.pending != nil {
            return plannerSwitch.active?.providerSpec ?? preferredPlannerModel?.providerSpec ?? "Configured route"
        }
        if let chosen = preferredPlannerModel ?? plannerSwitch.active { return chosen.providerSpec }
        // Surface a catalog selection without displaying arbitrary custom endpoint text.
        let first = defaults.string(forKey: "canopy.providerChain")?.split(separator: ",").first
        return RouteCatalog.options(for: .planning).first { !$0.providerSpec.isEmpty && $0.providerSpec == first.map(String.init) }?.providerSpec
            ?? "Configured route"
    }

    var plannerModelStatus: String? {
        if let pending = plannerSwitch.pending { return "Switch pending: \(pending.model.providerSpec)" }
        if let error = plannerSelectionError ?? plannerSwitch.error { return error }
        if let active = plannerSwitch.active {
            if let preferredPlannerModel, preferredPlannerModel != active {
                return "Last used: \(active.providerSpec) · Selected: \(preferredPlannerModel.providerSpec)"
            }
            return "Active: \(active.providerSpec)"
        }
        if let preferredPlannerModel { return "Selected: \(preferredPlannerModel.providerSpec)" }
        return nil
    }

    var canSelectPlannerModel: Bool {
        guard plannerSwitch.pending == nil, !external else { return false }
        return Self.plannerSelectionAllowed(idle: !isRunning && !liveEnabled,
                                            switchAvailable: taskStarted && plannerSwitchSupported,
                                            lesson: lesson, resuming: lessonResume)
    }

    static func plannerSelectionAllowed(idle: Bool, switchAvailable: Bool,
                                        lesson: PhotoshopLesson?, resuming lessonResume: LessonSample?) -> Bool {
        guard lesson == nil && lessonResume == nil else { return false }
        return idle || switchAvailable
    }

    func canSelectPlannerModel(_ model: PlannerModelSelection) -> Bool {
        if let provider = PlannerModelCatalog.subscriptionProviders.first(where: { $0.id == model.routeID }) {
            return canSelectPlannerModel && provider.canSignIn
        }
        return canSelectPlannerModel && !isRunning
    }

    func isSelectedPlannerModel(_ model: PlannerModelSelection) -> Bool {
        (plannerSwitch.pending?.model ?? preferredPlannerModel) == model
    }

    private var plannerLocalOnly: Bool { defaults.bool(forKey: "canopy.localOnly") }
    private var plannerCloudConsent: Bool { defaults.bool(forKey: "canopy.subscriptionAllowCloud") }

    func refreshPlannerModels() async {
        guard !plannerLocalOnly, !external else { return }
        guard let root = Self.locateRepoRoot() else {
            plannerCatalogStatus = "Canopy Brain is unavailable."
            return
        }
        plannerCatalogStatus = nil
        await plannerCatalog.refresh(repoRoot: root)
    }

    func signInToPlannerProvider(_ provider: PlannerCatalogProvider) async {
        guard !plannerLocalOnly, !external else { return }
        guard let root = Self.locateRepoRoot() else {
            plannerCatalogStatus = "Canopy Brain is unavailable."
            return
        }
        plannerCatalogStatus = nil
        await plannerCatalog.login(provider.id, repoRoot: root)
    }

    // A live model switch can leave a child on a different provider even when
    // its original launch arguments match. Recreate it only on the next request.
    private var requiresFreshSetupPlan = false

    func needsManagedLaunch(running: Bool, active: BrainLaunchPlan?, requested: BrainLaunchPlan) -> Bool {
        requiresFreshSetupPlan || !running || active != requested
    }

    var canApplySetup: Bool {
        !isRunning && !liveEnabled && !isLiveStreaming && !external && !nativeActionPending
            && grant == nil && connectionAttempt == nil && plannerSwitch.pending == nil
    }

    func applySetup(_ model: FirstRunSetupModel) -> Bool {
        guard canApplySetup, model.finishSetup() else { return false }
        if connection != nil { detachSession() }
        requiresFreshSetupPlan = true
        persistPlannerModel(nil)
        selectPlannerFallback(nil)
        plannerSwitch = PlannerSwitchState()
        plannerSelectionError = nil
        maxUSD = model.maxSpendUSD
        return true
    }

    func selectPlannerFallback(_ model: PlannerModelSelection?) {
        guard !isRunning, !liveEnabled, model.map(isSupportedSubscriptionModel(_:)) ?? true else { return }
        plannerFallback = model
        defaults.set(model?.providerSpec, forKey: "canopy.plannerFallback")
        defaults.removeObject(forKey: "canopy.savedRouteDigest")
        if connection != nil { detachSession() }
    }

    private var pendingProviderManagedBilling = false

    func selectPlannerModel(_ model: PlannerModelSelection?, allowProviderManagedBilling: Bool = false) {
        guard canSelectPlannerModel, model.map(canSelectPlannerModel(_:)) ?? !isRunning else { return }
        plannerSelectionError = nil
        if allowProviderManagedBilling {
            guard let model, plannerCatalog.providers.flatMap(\.models).contains(where: {
                $0.selection == model && $0.allowsProviderManagedBilling
            }) else { return }
        }
        if let model, isSubscriptionModel(model), (plannerLocalOnly || !plannerCloudConsent) {
            plannerSelectionError = "Enable subscription planner access in Settings before choosing this model."
            return
        }
        guard isRunning else {
            persistPlannerModel(model, allowProviderManagedBilling: allowProviderManagedBilling)
            if connection != nil { detachSession() }
            return
        }
        guard let model, let conn = connection, let request = plannerSwitch.begin(model) else { return }
        pendingProviderManagedBilling = allowProviderManagedBilling
        Task {
            guard connection === conn else { return }
            do {
                try await conn.switchPlannerModel(request, fallback: effectiveFallback(for: model),
                                                  allowSubscriptionCloud: plannerCloudConsent,
                                                  allowProviderManagedBilling: allowProviderManagedBilling)
            } catch {
                guard connection === conn else { return }
                plannerSwitch.finish(id: request.id, error: "Could not send the model switch request.")
            }
        }
    }

    private func persistPlannerModel(_ model: PlannerModelSelection?, allowProviderManagedBilling: Bool = false) {
        preferredPlannerModel = model
        defaults.set(model?.providerSpec, forKey: "canopy.preferredPlannerModel")
        defaults.set(allowProviderManagedBilling ? model?.providerSpec : nil,
                                  forKey: "canopy.providerManagedPlannerModel")
        defaults.removeObject(forKey: "canopy.savedRouteDigest")
    }

    private func isSubscriptionModel(_ model: PlannerModelSelection) -> Bool {
        PlannerModelCatalog.subscriptionProviders.contains { $0.id == model.routeID }
    }

    private func isSupportedSubscriptionModel(_ model: PlannerModelSelection) -> Bool {
        PlannerModelCatalog.subscriptionProviders.contains { $0.id == model.routeID && $0.canSignIn }
    }

    private func effectiveFallback(for model: PlannerModelSelection) -> PlannerModelSelection? {
        guard !plannerLocalOnly, plannerCloudConsent, isSupportedSubscriptionModel(model),
              let fallback = plannerFallback, fallback != model, isSupportedSubscriptionModel(fallback) else { return nil }
        return fallback
    }

    func plannerPrivacyChanged() {
        if pausedTask != nil || isRunning || liveEnabled { emergencyStop(reason: "Planner privacy settings changed") }
        else if connection != nil { detachSession() }
    }

    private func confirmExternal(_ pending: ExecutionBroker.Grant, text: String) {
        discardPausedTask()
        grant = pending
        isRunning = true
        statusLine = "Review paired client request"
        pendingApproval = statusLine
        activeEntryID = nil
        targetBundle = nil
        companion.transition(to: .confirming, text: statusLine)
        reviewPanel.presentGoal(text, mode: activeMode) { [weak self] approved in
            guard let self, self.grant == pending else { return }
            self.pendingApproval = nil
            guard approved else { self.declineExternal(); return }
            self.detachSession()
            self.external = true
            let target = self.foreground()
            self.targetBundle = target?.bundle
            guard self.canStart(self.activeMode, target: target) else { self.declineExternal(); return }
            self.start(text, mode: self.activeMode, target: target, notes: nil)
        }
    }

    private func declineExternal() {
        pendingApproval = nil
        takeoverDetector?.setReviewWindow(nil)
        reviewPanel.dismiss()
        release(stopped: true)
        isRunning = false
        statusLine = "Paired client request stopped"
        companion.finishTask(status: "stopped", text: statusLine, listening: isLiveStreaming)
    }

    private var grant: ExecutionBroker.Grant?
    private var external = false

    // Do not share conversation state, reviews or undo history between clients.
    private func detachSession() {
        editReviews = EditReviewAdmission()
        revokeVoiceDraftRecovery()
        clearLesson()
        endSharing()
        authority?.revoke()
        authority = nil
        takeoverDetector?.disarm()
        takeoverDetector?.stopLiveMonitor()
        takeoverDetector = nil
        connectionAttempt?.cancel()
        connectionAttempt = nil
        generation += 1
        observationGeneration += 1
        eventLoopTask?.cancel()
        eventLoopTask = nil
        let old = connection
        connection = nil
        plannerSwitch.disconnect()
        plannerSwitchSupported = false
        connectedMode = nil
        connectedProviders = []
        executor = nil
        boundTarget = nil
        inputDriver.removeEscapeMonitors()
        connectionState = .disconnected
        Task { await old?.stopAndDisconnect() }
    }

    private func reserve(_ body: String, mode: BrainExecutionMode) -> Bool {
        guard !isRunning, !nativeActionPending, grant == nil else { statusLine = "Busy"; return false }
        if mode == .drive || mode == .background {
            do { grant = try ExecutionBroker.local(body) }
            catch ExecutionBroker.Failure.busy { statusLine = "Busy"; return false }
            catch { statusLine = "Read-only • writer unavailable"; return false }
        }
        return true
    }

    private func release(stopped: Bool) {
        if let grant { ExecutionBroker.shared?.finish(grant, stopped: stopped) }
        grant = nil
        if external { external = false; detachSession() }
    }

    @discardableResult
    func sendCommand(_ text: String, mode: BrainExecutionMode) -> Bool {
        if mode == activeMode, PhotoshopLesson.acceptsTypedHandoff(text, waitingForClick: canHandoffLesson) {
            requestLessonHandoff()
            return lessonHandoffRequested
        }
        return submitCommand(text, mode: mode, notes: nil)
    }

    private func submitCommand(_ text: String, mode: BrainExecutionMode,
                             notes: (AppNotes.Review, Set<UUID>)?, resuming: LessonSample? = nil,
                             requiredReviewTarget: DesktopTarget? = nil, confirmedResume: Bool = false) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if notes == nil, resuming == nil, requiredReviewTarget == nil,
           let watch = WatchSubmission.classify(trimmed, mode: mode) {
            switch watch {
            case .stopAll:
                emergencyStop(reason: "Stopped")
            case .stopWatch:
                pipWatch.dismiss()
            case .explain(let message):
                showWatchMessage(message, goal: trimmed, mode: mode)
            case .offer(let kind, let notification, let language):
                guard canRecord, !conversations.isPrivate, mode == activeMode else {
                    showWatchMessage("Watch is unavailable during a task or in Private mode.", goal: trimmed, mode: mode)
                    return true
                }
                let target = pipWatchTarget()
                pipWatch.prepare(target, kind: kind, notification: notification, language: language)
                let message = target?.window == nil
                    ? "Focus the intended app and open the Watch picker to review the job."
                    : "Review the job and choose Start watching."
                showWatchMessage(message, goal: trimmed, mode: mode)
            }
            return true
        }
        guard hudVisible != false, !trimmed.isEmpty, !isRunning, !nativeActionPending,
              grant == nil, !reviewedVoice.isActive else { return false }
        if micEnabled { emergencyStop(reason: "Switched to typed input") }
        let target = foreground()
        if let requiredReviewTarget, target != requiredReviewTarget || !voiceDraftPrivacyAllowed {
            statusLine = "Voice suggestion expired. Type a new request."
            return false
        }
        if let (review, selected) = notes {
            guard mode == .dryRun, !liveEnabled,
                  appNotes.request(for: review, selected: selected, target: target,
                                   goal: text, isPrivate: conversations.isPrivate) != nil else {
                draft.notice = "App notes were not sent. Review them again in the intended window."
                return false
            }
        }
        let continuation = trimmed.lowercased() == "resume"
        let correcting = trimmed.lowercased().hasPrefix("actually,") || trimmed.lowercased().hasPrefix("actually use ")
        let resumeID = showsTaskSteps ? pausedTask : nil
        if continuation || correcting {
            guard resumeID != nil, mode == .drive, notes == nil, requiredReviewTarget == nil else {
                statusLine = "No paused Drive task in this conversation."
                return false
            }
            if correcting {
                pendingCorrection = trimmed
                statusLine = "Change staged. Type Resume to continue."
                return true
            }
            guard drivePause.allowsResume(confirmed: confirmedResume) else {
                if pausedTask == nil { discardPausedTask() }
                statusLine = pausedTask == nil ? "The paused task expired." : "Review the remaining steps before continuing."
                return true
            }
        }
        let textEditEntry = Self.isNewTextEditSubmission(trimmed)
        if textEditEntry {
            textEditFirstFailure = nil
            let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown"
            Self.textEditLog.info("build=\(version, privacy: .public) mode=\(mode.rawValue, privacy: .public) surface=local_composer operations=open,new_document,type")
        }
        let confirmations = defaults.object(forKey: "canopy.confirmations") as? Bool ?? true
        if textEditEntry, mode != .dryRun {
            let failure: (code: String, message: String)?
            if mode != .drive {
                failure = ("entry.drive_mode", "Creating and typing in a new TextEdit document requires Drive.")
            } else if !defaults.bool(forKey: "canopy.driveConsent") {
                failure = ("entry.drive_consent", "Drive consent is required in Settings.")
            } else if !confirmations {
                failure = ("entry.confirmations", "Enable confirmations to review the TextEdit edit.")
            } else if screenCaptureEnabled {
                failure = ("entry.screen_scope", "Stop screen sharing before requesting a new TextEdit window.")
            } else if target == nil {
                failure = ("entry.foreground_target", "Focus a supported app outside Canopy and submit again.")
            } else {
                failure = nil
            }
            if let failure {
                noteTextEditFailure(failure.code, force: true)
                statusLine = failure.message
                if beginTurn(goal: trimmed, target: target, mode: mode) { finishTurn(.blocked, summary: statusLine) }
                companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
                return false
            }
        }
        guard canStart(mode, target: target) else {
            if beginTurn(goal: trimmed, target: target, mode: mode) { finishTurn(.blocked, summary: statusLine) }
            return false
        }
        selectMode(mode)
        guard beginTurn(goal: trimmed, target: target, mode: mode, transientReply: notes != nil) else { return false }
        tracingTextEdit = textEditEntry
        guard reserve(trimmed, mode: mode) else {
            noteTextEditFailure("entry.writer")
            companion.finishTask(status: "blocked", text: statusLine, listening: isLiveStreaming)
            finishTurn(.refused, summary: statusLine)
            return false
        }
        beginHandoffProgress(goal: notes == nil ? trimmed : "", mode: mode)
        lessonResume = resuming
        let correction = continuation ? pendingCorrection : nil
        pendingCorrection = nil
        if continuation { drivePause.beginResume() } else { drivePause.stop() }
        pauseExpiry?.cancel()
        progressID = nil
        taskSteps = []
        progressConversation = conversations.selectedID
        progressPrivate = conversations.isPrivate
        start(trimmed, mode: mode, target: target, notes: notes, localReview: requiredReviewTarget != nil,
              resumeID: continuation ? resumeID : nil, correction: correction, confirmedResume: confirmedResume)
        return true
    }

    private func showWatchMessage(_ message: String, goal: String, mode: BrainExecutionMode) {
        guard !isRunning, !nativeActionPending else { return }
        statusLine = message
        companion.displayReply(message, listening: isLiveStreaming)
        if beginTurn(goal: goal, target: nil, mode: mode) {
            currentTurn?.receiveReply(message)
            finishTurn(.completed, summary: message)
        }
    }

    static func isNewTextEditSubmission(_ goal: String) -> Bool {
        goal.range(of: #"^open +textedit[ ,]+(?:then +)?create +a +new +blank +document[ ,]+(?:and +)?type +\S"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func noteTextEditFailure(_ predicate: String, force: Bool = false) {
        guard (force || tracingTextEdit), textEditFirstFailure == nil else { return }
        textEditFirstFailure = predicate
        Self.textEditLog.info("first_failed_predicate=\(predicate, privacy: .public)")
    }

    private func start(_ trimmed: String, mode: BrainExecutionMode, target: DesktopTarget?,
                       notes: (AppNotes.Review, Set<UUID>)?, localReview: Bool = false, resumeID: UUID? = nil,
                       correction: String? = nil, confirmedResume: Bool = false) {
        isRunning = true
        statusLine = "Connecting to Canopy Brain…"
        companion.transition(to: .thinking, text: statusLine)

        let requestedGeneration = generation
        let requestedTurn = currentTurn
        Task { @MainActor in
            guard requestedGeneration == generation, isRunning, currentTurn === requestedTurn else { return }
            var predicate = "entry.authenticated_route"
            do {
                try await ensureConnected(mode: mode)
                guard requestedGeneration == generation, currentTurn === requestedTurn, let conn = connection,
                      let turn = authority?.activeRevision else { return }
                if localReview {
                    let verifiedLocal = await conn.routeHandshake?.localOnly == true
                    guard verifiedLocal, voiceDraftPrivacyAllowed, connection === conn,
                          requestedGeneration == generation, currentTurn === requestedTurn else {
                        throw BrainProtocolError.invalidEnvelope("Voice suggestion requires Local only")
                    }
                }
                companion.transition(to: .thinking, text: trimmed)
                if hudVisible != true || mode == .guide { overlayController.show() }
                overlayController.update(annotations: annotationStore.items, companion: companion)

                guard !taskStarted else { return }
                predicate = "entry.initial_observation"
                try await observeTarget(on: conn, target: target)
                guard requestedGeneration == generation, currentTurn === requestedTurn, connection === conn, !taskStarted,
                      authority?.activeRevision == turn else { return }
                guard hudVisible != false, boundTarget == target, target == nil || foreground() == target else {
                    throw BrainProtocolError.invalidEnvelope("Target changed before submission")
                }
                if localReview && (!voiceDraftPrivacyAllowed || executor?.hasSensitiveContent != false) {
                    throw BrainProtocolError.invalidEnvelope("Voice suggestion context changed")
                }
                if lessonResume != nil {
                    guard mode == .drive, driveLessonEnabled, grant != nil, notes == nil else {
                        return emergencyStop(reason: "Drive authorization changed")
                    }
                    statusLine = "Rechecking Photoshop…"
                    try await conn.resumeLesson()
                    return
                }
                let request: String
                if let (review, selected) = notes {
                    guard activeMode == .dryRun, !liveEnabled, let executor, !executor.hasSensitiveContent,
                          executor.diagnosticObservation(background: false) == target,
                          let reviewedRequest = appNotes.request(for: review, selected: selected, target: foreground(),
                                                                 goal: review.goal, isPrivate: conversations.isPrivate) else {
                        throw BrainProtocolError.invalidEnvelope("App notes were not sent. Review them again in the intended window.")
                    }
                    request = reviewedRequest
                } else {
                    request = trimmed
                }
                statusLine = "Sent (\(mode.rawValue))"
                predicate = "entry.send_request"
                if let resumeID {
                    try await conn.resumeTask(resumeID, correction: correction, confirmed: confirmedResume)
                } else {
                    try await conn.sendTextRequest(request)
                }
            } catch {
                guard requestedGeneration == generation, currentTurn === requestedTurn else { return }
                noteTextEditFailure(predicate)
                if lessonResume != nil { return emergencyStop(reason: "Couldn’t resume the lesson in Drive") }
                overlayController.clearGuidance()
                statusLine = "Brain error: \(error.localizedDescription)"
                companion.finishTask(status: "failed", text: statusLine, listening: isLiveStreaming)
                overlayController.update(annotations: annotationStore.items, companion: companion)
                isRunning = taskStarted
                if !taskStarted {
                    finishTurn(.failed, summary: statusLine)
                    release(stopped: true)
                }
            }
        }
    }

    func selectMode(_ mode: BrainExecutionMode) {
        guard mode != activeMode else { return }
        emergencyStop(reason: "Changing mode")
        activeMode = mode
    }

    func setMicrophoneEnabled(_ enabled: Bool) {
        guard enabled != micEnabled else { return }
        guard enabled else { return emergencyStop(reason: "Microphone stopped") }
        guard hudVisible != false, !isRunning, !reviewedVoice.isActive else { return }
        guard let route = voiceChoice.liveRoute() else {
            statusLine = "Continuous listening requires a verified Whisper model. Choose Voice in Settings or keep typing."
            return
        }
        let target = foreground()
        guard canStart(activeMode, target: target) else { return }
        discardPausedTask()
        requestedVoice = route
        micEnabled = true
        statusLine = "Confirming local \(route.modelTitle)…"
        voiceWatch = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, self.requestedVoice == route else { return }
            self.emergencyStop(reason: "Voice confirmation timed out. Try again or keep typing.")
        }
        let current = generation
        let currentMedia = mediaGeneration
        Task { @MainActor in
            guard current == generation, currentMedia == mediaGeneration else { return }
            do {
                try await ensureConnected(mode: activeMode)
                guard current == generation, currentMedia == mediaGeneration, let conn = connection else { return }
                try await observeTarget(on: conn, target: target)
                guard current == generation, currentMedia == mediaGeneration else { return }
                let verifiedLocal = await conn.routeHandshake?.localOnly == true
                guard current == generation, currentMedia == mediaGeneration, connection === conn else { return }
                let reviewDraft = verifiedLocal && prepareVoiceDraftRecovery(route: route, target: boundTarget)
                try await conn.setLive(true, route: route, reviewDraft: reviewDraft)
            } catch {
                guard current == generation, currentMedia == mediaGeneration else { return }
                emergencyStop(reason: "Microphone unavailable. Check Voice settings or keep typing.")
            }
        }
    }

    private func endSharing(revokeVoiceDraft: Bool = true) {
        if screenCaptureEnabled && revokeVoiceDraft { revokeVoiceDraftRecovery() }
        writtenHints.cancel()
        windowStream?.close()
        windowStream = nil
        screenCaptureEnabled = false
        screenGeneration &+= 1
        observationGeneration &+= 1
        frameProbe = nil
    }

    func setScreenCaptureEnabled(_ enabled: Bool) {
        guard enabled != screenCaptureEnabled else { return }
        guard enabled else {
            if isRunning || nativeActionPending {
                emergencyStop(reason: "Screen sharing revoked", interrupted: true)
                return
            }
            overlayController.clearGuidance()
            endSharing()
            let gen = executor?.revokeCaptureScope() ?? 0
            let activeConn = connection
            let bundle = observedBundle
            Task {
                do { try await activeConn?.sendObservationHeld(generation: gen, reason: .scopeRevoked, scopeBundle: bundle) }
                catch {
                    if connection === activeConn { emergencyStop(reason: "Could not revoke screen sharing") }
                }
            }
            if !micEnabled {
                statusLine = "Screen sharing revoked"
            }
            return
        }
        guard hudVisible != false, !isRunning, !reviewedVoice.isActive else { return }
        let target = foreground()
        guard canStart(activeMode, target: target) else { return }
        guard let target, target.window != nil else {
            statusLine = "Focus an accessible window outside Canopy to share it"
            return
        }
        guard PermissionManager.currentSnapshot().screenRecording else {
            statusLine = "Grant Screen Recording permission in Setup to share a window"
            return
        }
        revokeVoiceDraftRecovery()
        discardPausedTask()
        windowStream = WindowFrameStream(target: target, authorized: { [weak self] in
            guard let self, self.screenCaptureEnabled, self.hudVisible != false,
                  self.authority?.isActive == true else { return false }
            return self.activeMode == .background || self.foreground() == target
        }, lostConsent: { [weak self] in
            self?.emergencyStop(reason: "Shared window changed or became unavailable", interrupted: true)
        })
        screenCaptureEnabled = true
        let current = generation
        let currentScreen = screenGeneration
        Task { @MainActor in
            guard current == generation, currentScreen == screenGeneration else { return }
            do {
                try await ensureConnected(mode: activeMode)
                guard current == generation, currentScreen == screenGeneration, let conn = connection else { return }
                // A concurrent mic start or submission already requests a visual observation.
                guard !isRunning, !micEnabled || isLiveStreaming else { return }
                try await observeTarget(on: conn, target: target)
            } catch {
                guard current == generation, currentScreen == screenGeneration, !isRunning else { return }
                endSharing()
                statusLine = "Screen capture error: \(error.localizedDescription)"
            }
        }
    }

    func setLiveVoiceAndScreen(_ enabled: Bool) {
        guard enabled else {
            emergencyStop(reason: "Live voice and screen stopped")
            return
        }
        setMicrophoneEnabled(true)
        if micEnabled { setScreenCaptureEnabled(true) }
    }

    func requestUndo() {
        guard canRequestUndo, let target = boundTarget, canStart(activeMode, target: target), targetIsCurrent,
              let conn = connection, let turn = authority?.activeRevision,
              reserve("undo", mode: activeMode) else { return }
        guard beginTurn(goal: "Undo window placement", target: target, mode: activeMode) else {
            release(stopped: true)
            return
        }
        beginHandoffProgress(goal: "", mode: activeMode)
        isRunning = true
        statusLine = "Undo requested"
        companion.transition(to: .thinking, text: statusLine)
        Task { @MainActor in
            guard connection === conn, authority?.activeRevision == turn else { return }
            do { try await conn.sendUndoRequest() }
            catch {
                if connection === conn { emergencyStop(reason: "Could not request undo") }
            }
        }
    }

    func emergencyStop(reason: String = "Stopped (Esc×2)", interrupted: Bool = false, takeover: Bool = false) {
        authority?.revoke()
        editReviews.invalidate()
        executor?.clearReview()
        unresolvedIntentPanel.cancel()
        noteTextEditFailure(interrupted ? "session.interrupted" : "session.stopped")
        writtenHints.cancel()
        clearLesson()
        pipWatch.dismiss()
        interruptedEdit = nil
        let unresolved = authority?.hasUnresolvedWrite == true || currentTurn?.uncertain == true
        pauseExpiry?.cancel()
        if takeover, !unresolved, taskStarted, let progressID {
            drivePause.hold(progressID)
            pauseExpiry = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(1800)) } catch { return }
                guard let self, self.pausedTask == progressID else { return }
                self.discardPausedTask()
                self.statusLine = "The paused task expired."
            }
        } else {
            drivePause.stop()
        }
        progressID = nil
        if pausedTask == nil { taskSteps = []; pendingCorrection = nil }
        let reason = unresolved
            ? reason + ". A desktop change may have occurred. Check the target." : reason
        finishTurn(interrupted ? .interrupted : .stopped, summary: reason, unresolved: unresolved)
        if reviewedVoice.isActive { reviewedVoice.stop() }
        inputMonitor.stop()
        authority = nil
        takeoverDetector?.disarm()
        takeoverDetector?.stopLiveMonitor()
        takeoverDetector = nil
        if isRunning && !external && !lastGoalText.isEmpty { handoffSummary = handoffDetail(reason) }
        release(stopped: true)
        generation += 1
        voiceWatch?.cancel()
        requestedVoice = nil
        micEnabled = false
        endSharing(revokeVoiceDraft: false)
        taskStarted = false
        observationWatch?.cancel()
        observationWatch = nil
        frameProbe = nil
        mediaGeneration += 1
        connectionAttempt?.cancel()
        connectionAttempt = nil
        connectedMode = nil
        connectedProviders = []
        reviewPanel.dismiss()
        executor?.revokeCaptureScope()
        executor = nil
        boundTarget = nil
        eventLoopTask?.cancel()
        eventLoopTask = nil
        let activeConn = connection
        connection = nil
        plannerSwitch.disconnect()
        plannerSwitchSupported = false
        let preservingTask = pausedTask != nil
        Task.detached { await activeConn?.stopAndDisconnect(preservingTask: preservingTask) }
        inputDriver.releaseAllHeldInputs()
        audio.stop()
        revokeVoiceDraftRecovery()
        inputDriver.removeEscapeMonitors()
        annotationStore.clearAll()
        companion.transition(to: .stopped, text: reason)
        overlayController.update(annotations: [], companion: companion)
        overlayController.hide()
        isLiveStreaming = false
        isRunning = false
        statusLine = reason
        connectionState = .stopped
    }

    func shutdownOnQuit() {
        emergencyStop(reason: "Shutting down", interrupted: true)
        Task { await claudeExternalAgent.stopSession(liveSession: self) }
        // The app exits as soon as this returns, so a Task would never get to stop the brain.
        processManager.stopForQuit()
    }

    // MARK: - Private

    private func invalidateGuidance() {
        annotationStore.clearAll()
        if !isRunning { frameProbe = nil }
        if companion.state == .guiding {
            companion.transition(to: isLiveStreaming ? .listening : .idle,
                                 text: isLiveStreaming ? "Live voice + screen" : "Canopy ready")
        }
        overlayController.update(annotations: [], companion: companion)
    }

    private func observeTarget(on conn: BrainConnection, target: DesktopTarget?, allowWindowChange: Bool = false,
                               after actionID: String? = nil, voiceQuery: String? = nil,
                               capture: Bool = true, frameSince: Double = 0) async throws {
        guard hudVisible != false, connection === conn, let executor,
              let gate = conn.authority, let turn = gate.activeRevision else { throw CancellationError() }
        if actionID == nil {
            executor.resetVisualHold()
            executor.clearNewDocumentBinding()
        }
        frameProbe = nil
        observationGeneration &+= 1
        let observationID = observationGeneration
        let mediaID = mediaGeneration
        overlayController.clearGuidance()
        let pinnedBackground = activeMode == .background && actionID != nil
        let mediaRequirement: MediaRequirement = screenCaptureEnabled && capture ? .imageRequired : .axSufficient
        // Freeze the candidate BEFORE observing AX. Never substitute a newer
        // JPEG after crawling, including during a suspended WebSocket send.
        let stream = windowStream
        var selected: CapturedObservationFrame?
        if mediaRequirement == .imageRequired {
            guard let stream, target == stream.target, !executor.captureHeld else {
                emergencyStop(reason: "Share the intended window again before continuing", interrupted: true)
                throw CancellationError()
            }
            selected = try? await stream.frame(since: frameSince)
            guard !Task.isCancelled, connection === conn, gate.activeRevision == turn,
                  windowStream === stream, observationID == observationGeneration,
                  mediaID == mediaGeneration else { throw CancellationError() }
        }
        guard let target, pinnedBackground || allowWindowChange || foreground() == target,
              let observation = executor.observe(mediaRequirement: mediaRequirement, matching: target,
                                                 allowWindowChange: allowWindowChange,
                                                 adaptiveLesson: lesson.map { $0.workflow != .photoshop } ?? false),
              let observed = executor.observedTarget, pinnedBackground || foreground() == observed
        else {
            if mediaRequirement == .imageRequired {
                emergencyStop(reason: "Shared window unavailable", interrupted: true)
                throw CancellationError()
            }
            boundTarget = nil
            guard gate.activeRevision == turn else { throw CancellationError() }
            if let voiceQuery {
                try await conn.replyToVoiceQuery(voiceQuery, observation: nil)
                return
            }
            try await conn.sendAXElements([], after: actionID)
            if actionID == nil && (activeMode != .dryRun || target != nil || screenCaptureEnabled) {
                throw BrainProtocolError.invalidEnvelope("Target changed or unavailable. Focus the intended window and try again.")
            }
            return
        }
        guard gate.activeRevision == turn else { throw CancellationError() }
        boundTarget = observed
        let revision: UUID?
        if isRunning || voiceQuery != nil {
            revision = overlayController.beginGuidance()
        } else {
            overlayController.refreshTarget()
            revision = nil
        }

        func evidence() throws -> LessonEvidence? {
            guard lesson != nil else { return nil }
            let approved = lesson?.phase == .approved
            let dispatched = lesson?.phase == .dispatched
            guard let revision, let sample = lessonSample(observation, executor),
                  sample.workflow == .photoshop || (!approved && !dispatched) ||
                    executor.nativeLessonControl(ref: sample.control.ref),
                  lesson?.observe(sample, revalidate: approved) == true else {
                throw BrainProtocolError.invalidEnvelope("The current lesson step could not be verified")
            }
            lessonRevision = revision
            return LessonEvidence(documentID: sample.document, statusVerified: executor.lessonStatusVerified)
        }

        // Intentional AX-only turn: requires neither image nor microphone.
        guard mediaRequirement == .imageRequired else {
            let axBinding = executor.currentCaptureBinding
            if let voiceQuery {
                try await conn.replyToVoiceQuery(
                    voiceQuery,
                    observation: observation,
                    guidanceRevision: revision,
                    binding: axBinding,
                    micAuthorized: micEnabled,
                    screenAuthorized: false, lesson: try evidence()
                )
            } else {
                try await conn.sendAXElements(
                    observation.elements,
                    activeApp: observation.bundleID,
                    after: actionID,
                    guidanceRevision: revision,
                    binding: axBinding,
                    micAuthorized: micEnabled,
                    screenAuthorized: false,
                    observation: observation, lesson: try evidence()
                )
            }
            return
        }
        func captureIsCurrent() -> Bool {
            connection === conn && screenCaptureEnabled && !Task.isCancelled &&
                gate.activeRevision == turn && mediaID == mediaGeneration &&
                observationID == observationGeneration && (pinnedBackground || foreground() == observed)
        }
        guard captureIsCurrent() else { throw CancellationError() }

        let scope = executor.captureScope()
        if let frame = selected, let stream, stream.target == observed, let scope,
           !WindowCaptureScope.containsSecureControl(in: observation.elements),
           scope.invalidationReason(comparedTo: frame.scope) == nil, stream.isCurrent(frame) {
            executor.bindVisualFrame(frame, stream: stream)
            let binding = executor.currentCaptureBinding
            frameProbe = WindowPlanProbe(frame, layoutRevision: stream.currentLayoutRevision)
            if let voiceQuery {
                try await conn.replyToVoiceQuery(
                    voiceQuery,
                    observation: observation,
                    frameSequence: frame.seq,
                    guidanceRevision: revision,
                    binding: binding,
                    micAuthorized: micEnabled,
                    screenAuthorized: true, lesson: try evidence()
                )
            } else {
                try await conn.sendAXElements(
                    observation.elements,
                    activeApp: observation.bundleID,
                    after: actionID,
                    guidanceRevision: revision,
                    binding: binding,
                    micAuthorized: micEnabled,
                    screenAuthorized: true,
                    observation: observation, lesson: try evidence()
                )
            }
            guard captureIsCurrent(), windowStream === stream, executor.captureScope() == scope,
                  executor.currentCaptureBinding == binding, stream.isCurrent(frame) else {
                if connection === conn, observationID == observationGeneration {
                    emergencyStop(reason: "Window changed while sharing the observation", interrupted: true)
                }
                throw CancellationError()
            }
            try await conn.sendScreenFrame(jpeg: frame.jpeg, seq: frame.seq, timestamp: frame.timestamp)
        } else {
            guard captureIsCurrent() else { throw CancellationError() }
            // Do not send even the AX text of a rejected visual observation.
            // In particular, do not submit the typed command after a failed pair.
            stream?.pause()
            let held = executor.holdCapture()
            let reason: CaptureInvalidationReason = executor.hasSensitiveContent
                ? .secureControlDetected : .windowAmbiguousOrMissing
            if let voiceQuery {
                try? await conn.replyToVoiceQuery(voiceQuery, observation: nil)
            } else {
                try? await conn.sendObservationHeld(generation: held, reason: reason, scopeBundle: observation.bundleID)
            }
            if connection === conn, observationID == observationGeneration {
                emergencyStop(reason: "Window unavailable or unsafe to share. Check the window and share again.",
                              interrupted: true)
            }
            throw CancellationError()
        }
    }

    private func ensureConnected(mode: BrainExecutionMode) async throws {
        if let conn = connection, connectedMode == mode {
            guard await conn.state == .connected, connection === conn, authority?.isActive == true else {
                if connection === conn { emergencyStop(reason: "Session no longer active", interrupted: true) }
                throw CancellationError()
            }
            return
        }
        if let pending = connectionAttempt { return try await pending.value }
        connectionState = .connecting
        let current = generation
        let pending = Task { try await self.connect(mode: mode) }
        connectionAttempt = pending
        defer {
            if generation == current {
                connectionAttempt = nil
                if connection == nil { connectionState = .disconnected }
            }
        }
        try await pending.value
    }

    private func connect(mode: BrainExecutionMode) async throws {
        try Task.checkCancellation()
        let autoStart = defaults.object(forKey: "canopy.autoStartBrain") as? Bool ?? true
        let legacyChain = defaults.string(forKey: "canopy.providerChain") ?? "fake:demo"
        let savedCap = defaults.double(forKey: "canopy.maxSpendUSD")
        let maxSpendUSD = savedCap > 0 ? savedCap : self.maxUSD
        let localOnly = defaults.bool(forKey: "canopy.localOnly")
        let integrationRaw = defaults.string(forKey: "canopy.integrationMode") ?? ""
        let integrationMode = BrainIntegrationMode(rawValue: integrationRaw) ?? .canopyUsesPlanner
        let savedRouteDigest = defaults.string(forKey: "canopy.savedRouteDigest")
        let expectedDigest = (savedRouteDigest?.isEmpty == false) ? savedRouteDigest : nil
        let preferred = integrationMode == .canopyUsesPlanner && !external ? preferredPlannerModel : nil
        let subscription = preferred.map(isSubscriptionModel) ?? false
        if let preferred, subscription, !isSupportedSubscriptionModel(preferred) {
            throw BrainProtocolError.invalidEnvelope("The selected subscription route is unavailable.")
        }
        if subscription && (!plannerCloudConsent || localOnly) {
            throw BrainProtocolError.invalidEnvelope("Enable subscription planner access or choose a model available in local-only mode")
        }
        let fallback = preferred.flatMap(effectiveFallback(for:))
        let selectedProviders = preferred.map { [$0.providerSpec, fallback?.providerSpec].compactMap { $0 } }
        let providerChain = selectedProviders?.joined(separator: ",") ?? legacyChain
        let driveConsent = defaults.bool(forKey: "canopy.driveConsent")
        let confirmations = defaults.object(forKey: "canopy.confirmations") as? Bool ?? true

        if mode == .drive && !driveConsent {
            throw BrainProtocolError.invalidEnvelope("Drive consent is required")
        }
        let gate = LiveExecutionAuthority(mode: mode)
        let takeoverConfig = HumanTakeoverConfig(pointerTolerance: PointerTolerance(
            storedValue: defaults.object(forKey: PointerTolerance.defaultsKey)
        ))
        let detector = mode == .drive ? HumanTakeoverDetector(revoking: gate, config: takeoverConfig) { [weak self, weak gate] event in
            guard let gate else { return }
            Task { @MainActor in
                guard let self, self.authority === gate else { return }
                self.emergencyStop(reason: event.kind == .monitorUnavailable
                    ? "Drive stopped because input monitoring failed" : "Drive stopped by human input",
                    takeover: event.kind != .monitorUnavailable)
            }
        } : nil
        detector?.arm(initialCursor: CGEvent(source: nil)?.location)
        guard gate.admit(detector: detector) else {
            detector?.stopLiveMonitor()
            throw BrainProtocolError.invalidEnvelope("Drive requires an active input monitor. Check Input Monitoring permission.")
        }
        authority = gate
        takeoverDetector = detector
        defer {
            if authority === gate && connection == nil {
                gate.revoke()
                detector?.stopLiveMonitor()
                takeoverDetector = nil
                authority = nil
            }
        }

        if autoStart, let repoRoot = brainRoot ?? Self.locateRepoRoot() {
            let plan = try BrainProcessManager.makeLaunchPlan(
                repoRoot: repoRoot,
                host: "127.0.0.1",
                port: port,
                providerChain: providerChain,
                maxSpendUSD: maxSpendUSD,
                localOnly: localOnly,
                pythonExecutable: pythonExecutable,
                subscriptionAllowCloud: subscription,
                subscriptionAllowFallback: fallback != nil,
                subscriptionProviderBilling: subscription && preferred?.providerSpec ==
                    defaults.string(forKey: "canopy.providerManagedPlannerModel")
                    ? preferred?.routeID : nil
            )
            let brainAlreadyRunning = await processManager.isRunning
            // Compare what was asked for: the brain may be on another port because this one was busy.
            let runningPlan = await processManager.requestedPlan
            if needsManagedLaunch(running: brainAlreadyRunning, active: runningPlan, requested: plan) {
                try Task.checkCancellation()
                try await processManager.start(plan: plan, secrets: keychain)
                try Task.checkCancellation()
                requiresFreshSetupPlan = false
            }
        }
        let ownerToken = await processManager.ownerToken

        try Task.checkCancellation()
        guard !requiresFreshSetupPlan, let ownerToken, !ownerToken.isEmpty, let plan = await processManager.activePlan,
              plan.providerChain == providerChain, plan.localOnly == localOnly else {
            throw BrainProtocolError.invalidEnvelope("Start Canopy's authenticated local brain")
        }
        guard gate.isActive else { throw CancellationError() }
        let conn = BrainConnection(url: plan.websocketURL, ownerToken: ownerToken, authority: gate)
        let deadline = ContinuousClock.now + .seconds(6)
        while true {
            try Task.checkCancellation()
            guard gate.isActive, await processManager.isRunning else {
                throw BrainProtocolError.invalidEnvelope("Local brain stopped before it was ready")
            }
            do {
                let revoked = drivePause.revoked
                try await conn.connect(
                    mode: mode, driveConsent: driveConsent, confirmations: confirmations,
                    reportTaskStarts: true, refreshVoice: true, lessons: !external, visualReview: !external,
                    generalActions: !external && lesson == nil,
                    micAuthorized: micEnabled,
                    screenAuthorized: screenCaptureEnabled, maxSpendUSD: maxSpendUSD,
                    localOnly: localOnly, integrationMode: integrationMode,
                    expectedRouteDigest: expectedDigest, expectedProviders: selectedProviders, revokedTasks: revoked
                )
                drivePause.acknowledge(revoked)
                guard drivePause.revoked.isEmpty else {
                    await conn.stopAndDisconnect()
                    throw CancellationError()
                }
                break
            } catch {
                let failure = error as NSError
                let warmingUp = (failure.domain == NSURLErrorDomain &&
                    [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost].contains(failure.code)) ||
                    (failure.domain == NSPOSIXErrorDomain &&
                     [Int(ECONNREFUSED), Int(ENOTCONN)].contains(failure.code))
                guard warmingUp, ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .milliseconds(120))
            }
        }
        let handshake = await conn.routeHandshake
        let supportsSwitch = await conn.supportsPlannerSwitch
        guard gate.isActive, !Task.isCancelled else {
            await conn.stopAndDisconnect()
            throw CancellationError()
        }
        if let handshake {
            connectedProviders = handshake.providers
            if let echoedCap = handshake.maxSpendUSD, echoedCap > 0 {
                self.maxUSD = echoedCap
            }
            if expectedDigest == nil, let digest = handshake.routeDigest, !digest.isEmpty {
                defaults.set(digest, forKey: "canopy.savedRouteDigest")
            }
        }
        let granted = await conn.supportsGeneralActions
        let general = DesktopActionExecutor.allowsGeneralActions(requested: !external && lesson == nil,
            granted: granted, paired: external, integration: integrationMode)
        guard gate.isActive, !Task.isCancelled else {
            await conn.stopAndDisconnect()
            throw CancellationError()
        }
        executor = DesktopActionExecutor(ownerToken: ownerToken, authority: gate)
        executor?.generalActions = general
        connectedMode = mode
        self.connection = conn
        plannerSwitchSupported = supportsSwitch && !external && integrationMode == .canopyUsesPlanner
        self.connectionState = .connected

        if mode != .drive && defaults === UserDefaults.standard {
            inputDriver.installDoubleEscapeMonitor { [weak self] in
                self?.emergencyStop(reason: "Emergency Stop (Esc×2)")
            }
        }

        let stream = await conn.eventStream()
        guard connection === conn, !Task.isCancelled else { return }
        eventLoopTask?.cancel()
        eventLoopTask = Task { @MainActor [weak self] in
            for await event in stream {
                guard let self, self.connection === conn, !Task.isCancelled else { break }
                await self.handleServerEvent(event)
            }
        }
    }

    // The socket may outlive its capture to confirm an interrupted edit.
    static func sendCapturedAudio(generation: Int, activeGeneration: () -> Int?,
                                  send: () async throws -> Void, onFailure: () -> Void) async {
        guard activeGeneration() == generation else { return }
        do { try await send() }
        catch {
            guard activeGeneration() == generation else { return }
            onFailure()
        }
    }

    // A missing speech provider must never leave the microphone running.
    private func beginCapture(_ route: VoiceRoute) async throws {
        guard micEnabled, !isLiveStreaming, requestedVoice == route,
              voiceChoice.liveRoute(recording: route.recording) == route, let conn = connection else {
            return emergencyStop(reason: "Voice confirmation changed. Microphone off.")
        }
        let current = mediaGeneration
        companion.transition(to: .listening, text: "Local \(route.modelTitle) · Listening")
        overlayController.show()
        overlayController.update(annotations: [], companion: companion)

        do {
            try await observeTarget(on: conn, target: boundTarget)
            guard connection === conn, current == mediaGeneration, micEnabled, !Task.isCancelled else { return }
            guard authority?.isActive == true, voiceChoice.liveRoute(recording: route.recording) == route else {
                return emergencyStop(reason: "Voice model no longer available.")
            }
            guard inputMonitor.start(onInterruption: { [weak self] in
                guard let self, self.connection === conn, current == self.mediaGeneration else { return }
                self.emergencyStop(reason: VoiceInputDeviceMonitor.interruptionMessage)
            }) else {
                throw BrainProtocolError.invalidEnvelope(VoiceInputDeviceMonitor.interruptionMessage)
            }
            isLiveStreaming = true
            statusLine = "Listening · Local \(route.modelTitle) · \(VoiceRoute.revision.prefix(8))"
            voiceWatch?.cancel()
            lastAudio = .now
            voiceWatch = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                    guard let self, self.requestedVoice == route, current == self.mediaGeneration else { return }
                    if self.voiceDraftBinding != nil && !self.voiceDraftPrivacyAllowed {
                        self.revokeVoiceDraftRecovery()
                    } else {
                        self.expireVoiceDraft(now: .now)
                    }
                    guard self.lastAudio.duration(to: .now) < .seconds(3),
                          self.voiceChoice.liveRoute(recording: route.recording) == route else {
                        self.emergencyStop(reason: "Voice interrupted. Start again or keep typing.")
                        return
                    }
                }
            }
            try overlayController.startWhileListening {
                try audio.startMicrophone { [weak self] pcm, seq, rms in
                    Task { @MainActor [weak self] in
                        guard let self, self.connection === conn, self.isLiveStreaming,
                              current == self.mediaGeneration else { return }
                        guard self.inputMonitor.isCurrent else {
                            self.emergencyStop(reason: VoiceInputDeviceMonitor.interruptionMessage)
                            return
                        }
                        self.lastAudio = .now
                        self.companion.updateAudioLevel(rms)
                        self.overlayController.update(annotations: self.annotationStore.items, companion: self.companion)
                        await Self.sendCapturedAudio(generation: current, activeGeneration: {
                            self.connection === conn && self.isLiveStreaming ? self.mediaGeneration : nil
                        }, send: {
                            try await conn.sendAudioPCM16(pcm, seq: seq)
                        }, onFailure: {
                            self.emergencyStop(reason: "Voice connection lost.")
                        })
                    }
                }
            }
        } catch {
            guard connection === conn, current == mediaGeneration else { return }
            throw error
        }
    }

    private func handleServerEvent(_ event: BrainServerEvent) async {
        // Only a fresh, scoped read may follow an interrupted edit. The writer
        // remains permanently revoked, even after a matching receipt.
        if let edit = interruptedEdit {
            switch event.lifecycleEvent {
            case .taskUpdated("stopped", _), .voiceStopped, .liveState("stopped"), .voiceObservation:
                // Stop and a replacement query can already be buffered. No new
                // voice turn or AX upload is needed to finish this handoff.
                return
            case .editReadbackAcknowledged(let echo):
                guard let conn = connection, let session = await conn.sessionID,
                      connection === conn, interruptedEdit === edit,
                      let command = edit.confirm(echo, session: session) else {
                    if interruptedEdit === edit { emergencyStop(reason: "Could not confirm interrupted edit") }
                    return
                }
                currentTurn?.confirmInterruptedEdit(command)
                emergencyStop(reason: "Voice stopped. The previous edit was verified. No new action was sent.",
                              interrupted: true)
            case .error, .disconnected, .liveState, .voiceUnavailable, .observationHeld:
                emergencyStop(reason: "Voice stopped")
            default: break
            }
            return
        }
        if lesson != nil || lessonResume != nil {
            switch event {
            case .lesson, .sessionCreated, .plannerModelActive, .budgetUpdate, .privacyRedacted, .disconnected, .observationHeld,
                 .voiceStopped, .liveState, .voiceUnavailable: break
            case .execute(let command) where command.kind == "lesson_press" && lesson?.phase == .ready: break
            case .statusUpdate, .assistantText, .drawAnnotation, .drawElement, .voiceOut, .voiceFeedback, .voiceDraftOffer: return
            default:
                return emergencyStop(reason: "Lesson interrupted. Check the target.")
            }
        }
        switch event.lifecycleEvent {
        case .lesson(let event):
            await handleLesson(event)
        case .editReadbackAcknowledged: return // No interrupted edit is pending.
        case .sessionCreated(let sid):
            statusLine = "Connected (\(sid.prefix(8)))"

        case .plannerModelSwitch(let id, let status, let model, let code):
            guard let pending = plannerSwitch.pending, pending.id == id else { return }
            switch status {
            case "applied":
                guard model == pending.model else {
                    plannerSwitch.finish(id: id, error: "Canopy Brain reported a different model.")
                    return
                }
                plannerSwitch.finish(id: id)
                connectedProviders = [pending.model.providerSpec]
                persistPlannerModel(pending.model, allowProviderManagedBilling: pendingProviderManagedBilling)
            case "failed":
                let message = switch code {
                case "auth_required": "Sign in before switching to this model."
                case "quota_exhausted": "The model’s included usage is exhausted."
                case "privacy_blocked": "Your privacy settings block this model."
                case "billing_unverified", "quota_unknown": "Included usage could not be verified."
                case "unsupported": "Canopy Brain cannot switch to this model during a task."
                case "cancelled": "The pending model switch was cancelled."
                case "busy": "Canopy Brain is already switching models."
                default: "Canopy Brain could not switch to this model."
                }
                plannerSwitch.finish(id: id, error: message)
            default: break
            }

        case .plannerModelActive(let model):
            plannerSwitch.confirmActive(model)
            connectedProviders = [model.providerSpec]

        case .instantReply: return // Normalized by lifecycleEvent above.
        case .assistantText(let text):
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            currentTurn?.receiveReply(text)
            statusLine = text
            companion.displayReply(text, listening: isLiveStreaming)
            overlayController.update(annotations: annotationStore.items, companion: companion)

        case .statusUpdate(let msg):
            if !msg.isEmpty {
                statusLine = msg
                companion.transition(to: .thinking, text: msg)
                overlayController.update(annotations: annotationStore.items, companion: companion)
            }

        case .drawElement(let revision, let ref, let kind):
            guard taskStarted, activeMode == .guide, let shape = AnnotationKind(rawValue: kind),
                  guidanceObservationIsCurrent(), let frame = executor?.guidanceFrame(ref: ref),
                  let rect = overlayController.elementRect(frame, revision: revision) else { return }
            annotationStore.add(ScreenAnnotation(id: "element-\(ref)", kind: shape, rect: rect,
                                                 elementRef: ref, targetRevision: revision))
            companion.transition(to: .guiding, text: "Guiding")
            overlayController.update(annotations: annotationStore.items, companion: companion)

        case .drawAnnotation(let revision, let id, let kind, let x, let y, let w, let h, let label):
            guard taskStarted, activeMode == .guide else { return }
            let unit = CGRect(x: x, y: y, width: w, height: h)
            guard guidanceObservationIsCurrent(),
                  let rect = overlayController.annotationRect(unit, revision: revision) else { return }
            let mappedKind = AnnotationKind(rawValue: kind.lowercased()) ?? .circle
            let ann = ScreenAnnotation(id: id, kind: mappedKind, rect: rect, label: label,
                                       targetRevision: revision)
            _ = annotationStore.add(ann)
            annotationStore.pruneExpired(now: Date().timeIntervalSince1970)
            companion.transition(to: .guiding, text: label ?? "Guiding")
            overlayController.update(annotations: annotationStore.items, companion: companion)

        case .clearOverlay(let revision):
            overlayController.clearGuidance(revision: revision)

        case .voiceObservation(let requestID):
            discardVoiceDraft()
            guard let conn = connection, micEnabled, isLiveStreaming, !taskStarted else { return }
            do {
                guard !isRunning, reserve(requestID, mode: activeMode) else {
                    try await conn.replyToVoiceQuery(requestID, observation: nil)
                    return
                }
                guard beginTurn(goal: "", target: boundTarget, mode: activeMode, liveVoice: true) else {
                    release(stopped: true)
                    try await conn.replyToVoiceQuery(requestID, observation: nil)
                    return
                }
                isRunning = true
                beginHandoffProgress(goal: "", mode: activeMode)
                statusLine = "Checking voice target…"
                companion.transition(to: .thinking, text: statusLine)
                try await observeTarget(on: conn, target: boundTarget, voiceQuery: requestID)
            } catch {
                if connection === conn { emergencyStop(reason: "Could not refresh the voice target") }
            }

        case .review(let review):
            guard authority?.isActive == true, validateVisualPlan() else { return }
            guard taskStarted, boundTarget != nil, targetIsCurrent else {
                noteTextEditFailure("review.original_target")
                emergencyStop(reason: "Review target unavailable or changed")
                return
            }
            presentReview(review)

        case .execute(let action):
            guard authority?.isActive == true else { return }
            guard taskStarted, boundTarget != nil, targetIsCurrent else {
                noteTextEditFailure("dispatch.original_target")
                emergencyStop(reason: "Desktop action target unavailable or changed")
                return
            }
            takeoverDetector?.setReviewWindow(nil)
            editReviews.invalidate()
            reviewPanel.dismiss()
            await executeServerAction(action)

        case .taskStarted(let mode, let target):
            guard hudVisible != false, isRunning, !taskStarted, mode == activeMode,
                  target == observedBundle, targetIsCurrent else {
                emergencyStop(reason: "Execution mode or target changed")
                return
            }
            taskStarted = true
            watchObservation()
            if companion.state != .thinking {
                companion.transition(to: .thinking, text: "Working…")
                overlayController.update(annotations: annotationStore.items, companion: companion)
            }
            isRunning = true
            statusLine = "Working…"

        case .taskProgress(let id, let steps):
            guard taskStarted, isRunning, activeMode == .drive, !external else { return }
            drivePause.resumed()
            progressID = id
            taskSteps = steps
        case .taskUpdated(let status, let summary):
            drivePause.resumed()
            progressID = nil
            taskSteps = []
            guard isRunning else {
                if status == "stopped" { authority?.finishInterruption() }
                return
            }
            let retainsGuide = activeMode == .guide && status == "preview" &&
                !annotationStore.items.isEmpty && guidanceObservationIsCurrent()
            taskStarted = false
            if !retainsGuide { frameProbe = nil }
            takeoverDetector?.setReviewWindow(nil)
            observationWatch?.cancel()
            observationWatch = nil
            reviewPanel.dismiss()
            executor?.clearReview()
            executor?.clearNewDocumentBinding()
            if status == "stopped" {
                authority?.finishInterruption()
                if authority?.hasUnresolvedWrite == true {
                    emergencyStop(reason: "Interrupted", interrupted: true)
                    return
                }
            }
            if !external && !lastGoalText.isEmpty {
                handoffSummary = handoffDetail(summary.isEmpty ? status : summary)
                handoffTarget = observedBundle ?? handoffTarget
            }
            let unresolved = currentTurn?.uncertain == true || authority?.hasUnresolvedWrite == true
            let outcome: ConversationEntry.Status = status == "stopped" && summary == "Interrupted"
                ? .interrupted : ConversationTurn.status(status)
            if !["completed", "preview", "response"].contains(status) {
                noteTextEditFailure("brain.task_outcome")
            }
            let message = summary.isEmpty ? status : summary
            finishTurn(outcome, summary: message, unresolved: unresolved)
            release(stopped: status == "stopped")
            // A completed Guide preview is the marker's display interval.
            // Keep the original expiry and revision. Late draws still require taskStarted.
            let guided = retainsGuide && !annotationStore.items.isEmpty
            if !guided { overlayController.clearGuidance() }
            statusLine = unresolved ? "A desktop change may have occurred. Check the target before trying again." : message
            isRunning = false
            if unresolved {
                companion.finishTask(status: "unverified", text: statusLine, listening: isLiveStreaming)
            } else if case .instantReply = event {
                companion.displayReply(summary, listening: isLiveStreaming)
            } else if guided {
                companion.transition(to: .guiding, text: statusLine)
            } else {
                companion.finishTask(status: status, text: statusLine, listening: isLiveStreaming)
            }
            overlayController.update(annotations: annotationStore.items, companion: companion)

        case .budgetUpdate(let report):
            spentUSD = report.spentUSD
            maxUSD = report.maxUSD
            if report.remainingUSD <= 0 {
                emergencyStop(reason: "BudgetGuard cap reached")
            }

        case .privacyRedacted(let count):
            redactionCount += count

        case .voiceReady(let route):
            do {
                try await beginCapture(route)
            } catch {
                emergencyStop(reason: "Could not start voice. Try again or keep typing.")
            }

        case .liveState("listening"):
            emergencyStop(reason: "Brain did not confirm the selected voice model.")

        case .voiceStopped(let message):
            emergencyStop(reason: message)

        case .liveState("stopped"):
            emergencyStop(reason: "Live voice and screen stopped")

        case .liveState:
            emergencyStop(reason: "Unexpected live voice state.")

        case .observationHeld:
            revokeVoiceDraftRecovery()
            overlayController.clearGuidance()
            observationGeneration &+= 1
            frameProbe = nil
            executor?.holdCapture()
            windowStream?.pause()

        case .voiceUnavailable:
            emergencyStop(reason: "Voice unavailable. Check the local model and launch settings or keep typing.")

        case .voiceOut:
            // Live replies are text only. PCM neither plays nor drives the face.
            break

        case .voiceFeedback(let message):
            updateVoiceFeedback(message)

        case .voiceDraftOffer(let recording, let command):
            presentVoiceDraftOffer(command, recording: recording, currentRecording: confirmedVoice?.recording) {
                self.currentVoiceDraftBinding()?.recording == recording
            }

        case .error(let msg):
            overlayController.clearGuidance()
            statusLine = "Error: \(msg)"
            companion.finishTask(status: "failed", text: statusLine, listening: isLiveStreaming)
            // A rejected second command or bad packet does not finish the worker.
            isRunning = taskStarted
            if !taskStarted {
                finishTurn(.failed, summary: statusLine)
                release(stopped: true)
            }

        case .disconnected:
            emergencyStop(reason: "Disconnected from Canopy Brain", interrupted: true)
            connectionState = .disconnected
        }
    }


    private var voiceDraftPrivacyAllowed: Bool {
        activeMode != .drive && defaults.bool(forKey: "canopy.localOnly") &&
            !conversations.isPrivate && !external && hudVisible != false
    }

    private func prepareVoiceDraftRecovery(route: VoiceRoute, target: DesktopTarget?) -> Bool {
        revokeVoiceDraftRecovery()
        guard route.language == "en", voiceDraftPrivacyAllowed, let target,
              let window = target.window, foreground() == target,
              WindowCaptureScope.focused(pid: target.pid, bundle: target.bundle, observedWindow: window) != nil else {
            return false
        }
        let binding = VoiceDraftBinding(recording: route.recording, captureGeneration: mediaGeneration,
                                        screenGeneration: screenGeneration, target: target)
        guard let remove = PipWatchFocus.install(pid: target.pid, observeElement: true, changed: { [weak self] in
            guard let self, self.voiceDraftBinding == binding else { return }
            self.revokeVoiceDraftRecovery()
        }) else { return false }
        removeVoiceDraftFocus = remove
        voiceDraftBinding = binding
        let recording = binding.recording
        voiceDraftActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.voiceDraftBinding?.recording == recording else { return }
                self.revokeVoiceDraftRecovery()
            }
        }
        return true
    }

    private func currentVoiceDraftBinding(recheckPrivacy: Bool = false) -> VoiceDraftBinding? {
        guard voiceDraftPrivacyAllowed, isLiveStreaming, micEnabled, authority?.isActive == true,
              let binding = voiceDraftBinding, boundTarget == binding.target, let window = binding.target.window,
              binding.matches(recording: confirmedVoice?.recording, generation: mediaGeneration,
                              screenGeneration: screenGeneration, target: foreground())
        else { return nil }
        if recheckPrivacy && WindowCaptureScope.focused(
            pid: binding.target.pid, bundle: binding.target.bundle, observedWindow: window
        ) == nil { return nil }
        return binding
    }

    func presentVoiceDraftOffer(_ command: VoiceDraftCommand, recording: UUID, currentRecording: UUID?,
                                canStage: () -> Bool) {
        guard isLiveStreaming, recording == currentRecording else { return }
        guard activeMode != .drive, !isRunning, !nativeActionPending, !reviewedVoice.isActive,
              draft.pendingTranscript == nil, draft.text.isEmpty, voiceDraftReview.stage != .editing,
              canStage() else {
            updateVoiceFeedback(Self.voiceDraftRetry)
            return
        }
        voiceDraftReview.offer(command, now: .now)
        presentVoiceFeedback(Self.voiceDraftPrompt)
    }

    func updateVoiceFeedback(_ message: String) {
        presentVoiceFeedback(message)
        if voiceDraftReview.stage == .available { discardVoiceDraft() }
    }

    func expireVoiceDraft(now: ContinuousClock.Instant) {
        if !voiceDraftReview.isCurrent(now: now) { discardVoiceDraft() }
    }

    func revealVoiceDraft() -> Bool {
        guard !isRunning, !nativeActionPending, !reviewedVoice.isActive, draft.text.isEmpty, draft.pendingTranscript == nil,
              currentVoiceDraftBinding(recheckPrivacy: true) != nil,
              let text = voiceDraftReview.reveal(now: .now) else {
            discardVoiceDraft()
            return false
        }
        draft.load(text)
        draft.reviewingVoice = true
        return true
    }

    func discardVoiceDraft() {
        guard voiceDraftReview.stage != .idle else { return }
        if voiceDraftReview.stage == .editing {
            draft.text = ""
            draft.notice = ""
            draft.resetVoiceReview()
        }
        voiceDraftReview = VoiceDraftReview()
        if statusLine == Self.voiceDraftPrompt { statusLine = Self.voiceDraftRetry }
        if companion.statusText == Self.voiceDraftPrompt {
            companion.displayVoiceFeedback(Self.voiceDraftRetry)
            overlayController.update(annotations: annotationStore.items, companion: companion)
        }
    }

    private func revokeVoiceDraftRecovery() {
        voiceDraftBinding = nil
        if let voiceDraftActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(voiceDraftActivationObserver)
            self.voiceDraftActivationObserver = nil
        }
        removeVoiceDraftFocus?()
        removeVoiceDraftFocus = nil
        discardVoiceDraft()
    }

    func presentVoiceFeedback(_ message: String) {
        guard isLiveStreaming,
              !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        statusLine = message
        companion.displayVoiceFeedback(message)
        overlayController.update(annotations: annotationStore.items, companion: companion)
    }

    // MARK: - Interactive teaching

    @Published private var lesson: PhotoshopLesson?
    private var lessonTurn: LessonEvent.Start?
    private var lessonResume: LessonSample?
    @Published private var lessonHandoffRequested = false
    private var lessonMouse: Any?
    private var lessonWatch: Task<Void, Never>?
    private var lessonRevision: UUID?
    private var lessonDeadline: Task<Void, Never>?
    @Published private var lessonControlPending = false
    var waitingForLessonClick: Bool { lesson?.phase == .waiting && !lessonHandoffRequested && !lessonControlPending }
    var canHandoffLesson: Bool {
        guard waitingForLessonClick, let workflow = lesson?.workflow else { return false }
        return PhotoshopLesson.canOfferHandoff(workflow, mode: activeMode,
                                               consent: driveLessonEnabled, granted: grant != nil)
    }
    var lessonPaused: Bool { lesson?.phase == .paused && !lessonControlPending }

    func toggleLessonPause() {
        guard waitingForLessonClick || lessonPaused, let conn = connection else { return }
        let request = lessonPaused ? "resume lesson" : "pause lesson"
        lessonControlPending = true
        stopWaitingForClick()
        overlayController.clearGuidance()
        limitLessonTurn()
        Task {
            do { try await conn.sendTextRequest(request) }
            catch { if connection === conn { emergencyStop(reason: "Couldn’t update the lesson") } }
        }
    }

    private var driveLessonEnabled: Bool {
        defaults.bool(forKey: "canopy.driveConsent") &&
            (defaults.object(forKey: "canopy.confirmations") as? Bool ?? true)
    }

    private func stopWaitingForClick() {
        if let lessonMouse { NSEvent.removeMonitor(lessonMouse) }
        lessonMouse = nil
        lessonWatch?.cancel()
        lessonWatch = nil
    }

    private func clearLesson() {
        stopWaitingForClick()
        lessonDeadline?.cancel()
        lessonDeadline = nil
        lessonTurn = nil
        lessonResume = nil
        lessonHandoffRequested = false
        lessonControlPending = false
        lesson = nil
        lessonRevision = nil
        authority?.setLessonWaiting(false, detector: takeoverDetector)
    }

    private func limitLessonTurn(seconds: Int = 15) {
        lessonDeadline?.cancel()
        lessonDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            self?.emergencyStop(reason: "The lesson timed out. Check the target before continuing.")
        }
    }

    private func lessonTargetCurrent(_ sample: LessonSample) -> Bool {
        guard let executor, targetIsCurrent, boundTarget?.bundle == sample.bundle, authority?.isActive == true,
              executor.lessonDocumentID == sample.document, !executor.hasSensitiveContent,
              executor.currentCaptureBinding.windowID == sample.window,
              executor.captureGeneration == sample.generation,
              sample.liveControlsMatch({ executor.lessonGuidanceFrame(ref: $0) }),
              windowStream?.consentIsCurrent != false else { return false }
        return true
    }

    private func lessonCueCurrent(_ sample: LessonSample) -> Bool {
        guard let revision = lessonRevision else { return false }
        return overlayController.isGuidePipCurrent(nearAXFrame: sample.frame, revision: revision)
    }

    private func waitForLessonClick(_ sample: LessonSample, renewal: Bool = false) {
        guard let conn = connection else { return }
        stopWaitingForClick()
        authority?.setLessonWaiting(true, detector: takeoverDetector)
        let shown = ProcessInfo.processInfo.systemUptime
        lessonMouse = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard event.timestamp >= shown, let cg = event.cgEvent,
                  cg.getIntegerValueField(.eventSourceUserData) == 0,
                  let window = UInt32(exactly: cg.getIntegerValueField(.mouseEventWindowUnderMousePointer))
            else { return }
            let point = cg.location
            MainActor.assumeIsolated {
                guard let self, self.connection === conn, self.lesson?.sample == sample,
                      self.waitingForLessonClick, self.lessonTargetCurrent(sample), self.lessonCueCurrent(sample),
                      let next = sample.clickedStep(at: point), let clicked = sample.clickTargets[next],
                      self.executor?.lessonGuidanceFrame(ref: clicked.ref) == LessonSample.frame(of: clicked),
                      self.lesson?.click(window: window, point: point) == true else { return }
                self.stopWaitingForClick()
                self.overlayController.clearGuidance()
                self.limitLessonTurn()
                self.statusLine = "Checking what changed…"
                self.lessonWatch = Task { @MainActor in
                    do {
                        guard self.connection === conn, let executor = self.executor,
                              let expected = sample.expectedEffect(after: next),
                              await executor.waitForLessonEffect(expected, replacing: clicked.label) != nil,
                              self.connection === conn, let id = self.lesson?.id, self.lesson?.phase == .clicked
                        else { throw CancellationError() }
                        try await conn.checkLesson(id)
                    } catch {
                        if self.connection === conn { self.emergencyStop(reason: "I couldn’t verify the effect. Check the target before continuing.") }
                    }
                }
            }
        }
        guard lessonMouse != nil else { return emergencyStop(reason: "Click monitoring is unavailable") }
        if !renewal { limitLessonTurn(seconds: 90) }
        lessonWatch = Task { [weak self] in
            let refresh = ContinuousClock.now + .seconds(4)
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                guard let self, self.connection === conn, self.waitingForLessonClick else { return }
                guard self.targetIsCurrent, self.guidanceObservationIsCurrent() else {
                    return self.emergencyStop(reason: "The active window changed. Return to the original window to continue.")
                }
                if .now >= refresh || !self.lessonTargetCurrent(sample) || !self.lessonCueCurrent(sample) {
                    // Renew only after a fresh AX scan of the exact same control.
                    guard let executor = self.executor, let target = self.boundTarget,
                          let observation = executor.observe(matching: target, adaptiveLesson: sample.workflow != .photoshop),
                          let updated = self.lessonSample(observation, executor),
                          self.lessonTargetCurrent(updated) else {
                        return self.emergencyStop(reason: "The control is no longer visible. Check the current window.")
                    }
                    if self.lesson?.recheck(updated) == true {
                        self.stopWaitingForClick()
                        self.overlayController.clearGuidance()
                        self.limitLessonTurn()
                        self.statusLine = "The controls changed. I’ll check the next step."
                        guard let id = self.lesson?.id else { return }
                        Task { @MainActor [weak self] in
                            guard let self, self.connection === conn, self.lesson?.phase == .rechecking else { return }
                            do { try await conn.checkLesson(id) }
                            catch { if self.connection === conn { self.emergencyStop(reason: "Couldn’t refresh the lesson") } }
                        }
                        return
                    }
                    guard self.lesson?.refresh(updated) == true,
                          self.lessonTargetCurrent(updated),
                          let revision = self.overlayController.beginGuidance(),
                          self.overlayController.showGuidePip(nearAXFrame: updated.frame, revision: revision, caption: updated.cue)
                    else { return self.emergencyStop(reason: "The control changed or is no longer visible. Check the current window.") }
                    self.lessonRevision = revision
                    self.waitForLessonClick(updated, renewal: true)
                    return
                }
            }
        }
    }

    func requestLessonHandoff() {
        guard let conn = connection, canHandoffLesson, let sample = lesson?.sample,
              lessonTargetCurrent(sample), guidanceObservationIsCurrent(), lessonCueCurrent(sample) else { return }
        guard driveLessonEnabled else {
            statusLine = "Enable Drive consent and confirmations in Settings before handing over."
            return
        }
        guard sample.workflow == .photoshop || executor?.nativeLessonControl(ref: sample.control.ref) == true else {
            statusLine = "I can point to this control. Press it manually to continue."
            return
        }
        stopWaitingForClick()
        overlayController.clearGuidance()
        lessonHandoffRequested = true
        limitLessonTurn()
        Task {
            guard connection === conn, lessonHandoffRequested, let id = lesson?.id else { return }
            guard lesson?.sample == sample, lessonTargetCurrent(sample), guidanceObservationIsCurrent() else {
                return emergencyStop(reason: "The original Guide target changed before handoff.")
            }
            do { try await conn.handoffLesson(id) }
            catch { if connection === conn { emergencyStop(reason: "Couldn’t request handoff") } }
        }
    }

    private func switchLessonToDrive(_ sample: LessonSample) {
        guard sample.workflow == .photoshop, driveLessonEnabled, let document = executor?.observedDocument,
              let target = boundTarget,
              lessonTargetCurrent(sample) else {
            return emergencyStop(reason: "Check Photoshop, Drive consent and confirmations before handing over.")
        }
        let current = generation
        limitLessonTurn(seconds: 32)
        pendingApproval = "Review the switch to Drive"
        overlayController.clearGuidance()
        reviewPanel.presentLesson(document: document, step: sample.step.label, effect: "", switchMode: true) {
            [weak self] approved in
            guard let self, current == self.generation else { return }
            guard approved, self.driveLessonEnabled, self.lessonTargetCurrent(sample), self.guidanceObservationIsCurrent() else {
                return self.emergencyStop(reason: "Drive switch declined or target changed")
            }
            // Retire the entire Guide socket, including mic, frames, references and authority.
            self.selectMode(.drive)
            guard self.foreground() == target,
                  self.submitCommand("Actually, you do it", mode: .drive, notes: nil, resuming: sample)
            else { return }
            self.limitLessonTurn()
        }
    }

    private func lessonSample(_ observation: DesktopObservation, _ executor: DesktopActionExecutor) -> LessonSample? {
        guard let workflow = lesson?.workflow, workflow.supports(observation.bundleID), observation.scanStatus == "complete",
              observation.layer == nil, let document = executor.lessonDocumentID,
              let sample = LessonSample(scope: observation.scopeID, document: document,
                                        binding: executor.currentCaptureBinding, elements: observation.elements,
                                        statusVerified: executor.lessonStatusVerified, workflow: workflow,
                                        bundle: observation.bundleID),
              sample.liveControlsMatch({ executor.lessonGuidanceFrame(ref: $0) }) else { return nil }
        return sample
    }

    private func handleLesson(_ event: LessonEvent) async {
        guard !external, let conn = connection, let gate = authority, gate.isActive,
              let executor, let target = boundTarget,
              target.window != nil, targetIsCurrent, hudVisible != false else {
            return emergencyStop(reason: "Focus a supported app window to continue the lesson.")
        }
        func stop() { emergencyStop(reason: "I couldn’t verify this lesson step. Check the same window before continuing.") }
        switch event {
        case .started(let start):
            let workflow = start.workflow ?? .photoshop
            guard !taskStarted, start.mode == activeMode, start.target_app == target.bundle, workflow.supports(target.bundle),
                  lesson == nil || lesson?.workflow == workflow,
                  workflow == .photoshop || (foreground() == target &&
                      (!start.handoff || (workflow.allowsReviewedPress && activeMode == .drive && grant != nil))),
                  lesson == nil || start.lesson_id == lesson?.id,
                  start.origin != "voice" || (micEnabled && isLiveStreaming) else { return stop() }
            if lesson == nil {
                guard !start.handoff, start.origin != "check",
                      (start.origin == "resume") == (lessonResume != nil) else { return stop() }
                if !isRunning {
                    guard start.origin == "voice", reserve(start.lesson_id.uuidString, mode: activeMode),
                          beginTurn(goal: "", target: target, mode: activeMode, liveVoice: true) else { return stop() }
                    isRunning = true
                    beginHandoffProgress(goal: "", mode: activeMode)
                }
                lesson = PhotoshopLesson(id: start.lesson_id, workflow: workflow)
            } else if start.handoff {
                guard let sample = lesson?.sample,
                      lessonTargetCurrent(sample), guidanceObservationIsCurrent(),
                      (start.origin == "voice" ? lessonCueCurrent(sample) : lessonHandoffRequested),
                      lesson?.handoff() == true else { return stop() }
                stopWaitingForClick()
                overlayController.clearGuidance()
                lessonHandoffRequested = false
                guard driveLessonEnabled, activeMode != .drive || grant != nil else {
                    return emergencyStop(reason: "Enable Drive consent and confirmations before handing over.")
                }
            } else {
                guard (start.origin == "check" && (lesson?.phase == .clicked || lesson?.phase == .rechecking))
                    || (start.origin == "resume" && lesson?.phase == .paused) else { return stop() }
            }
            taskStarted = true
            lessonControlPending = false
            lessonTurn = start
            overlayController.show()
            limitLessonTurn()

        case .query(let query):
            guard taskStarted, let turn = lessonTurn, turn.origin == query.origin,
                  turn.handoff == query.handoff, query.revalidate == (lesson?.phase == .approved),
                  lesson?.phase != .reviewing else { return stop() }
            do {
                try await observeTarget(on: conn, target: target, voiceQuery: query.request_id,
                                        frameSince: Date().timeIntervalSince1970)
            } catch { if connection === conn { stop() } }

        case .approval(let review):
            guard taskStarted, lessonTurn?.handoff == true, activeMode == .drive, grant != nil,
                  driveLessonEnabled, lesson?.offer(review) == true, let sample = lesson?.sample,
                  let effect = sample.expectedEffect,
                  lessonTargetCurrent(sample), validateVisualPlan(),
                  executor.prepareLessonPress(ref: sample.control.ref, target: sample.control.label,
                                              expect: effect, reviewID: review.review_id,
                                              workflow: sample.workflow) else { return stop() }
            let appName = sample.appName
            let location: String
            if sample.workflow == .photoshop {
                guard let document = executor.observedDocument else { return stop() }
                location = document
            } else {
                location = "Current window in \(appName)"
            }
            gate.setLessonWaiting(true, detector: takeoverDetector)
            limitLessonTurn(seconds: 33)
            pendingApproval = "Review “\(sample.control.label)” in \(appName)"
            statusLine = pendingApproval ?? ""
            companion.transition(to: .confirming, text: statusLine)
            overlayController.clearGuidance()
            reviewPanel.presentLesson(document: location, step: sample.control.label, effect: effect,
                                      switchMode: false, appName: appName) {
                [weak self] approved in
                guard let self, self.connection === conn, self.lesson?.review == review else { return }
                self.pendingApproval = nil
                self.takeoverDetector?.setReviewWindow(nil)
                let allowed = approved && self.driveLessonEnabled && self.lessonTargetCurrent(sample) &&
                    self.guidanceObservationIsCurrent() &&
                    (sample.workflow == .photoshop || executor.nativeLessonControl(ref: sample.control.ref)) &&
                    self.lesson?.approve(review) == true
                self.limitLessonTurn()
                if allowed { gate.setLessonWaiting(false, detector: self.takeoverDetector) }
                Task {
                    guard self.connection === conn, gate.isActive else { return }
                    do { try await conn.replyToLessonReview(review.review_id, approved: allowed) }
                    catch { if self.connection === conn { self.emergencyStop(reason: "Review delivery failed") } }
                }
            }
            takeoverDetector?.setReviewWindow(reviewPanel.windowNumber)

        case .updated(let update):
            if update.status == "paused" {
                guard !taskStarted, lesson?.pause(update) == true else { return stop() }
                lessonControlPending = false
                stopWaitingForClick()
                overlayController.clearGuidance()
                // Keep the existing no-write fence until the same lesson resumes or stops.
                limitLessonTurn(seconds: 90)
                statusLine = "Lesson paused. Resume when you’re ready."
                companion.transition(to: .guiding, text: statusLine)
                return
            }
            if taskStarted, lessonTurn?.handoff == true, let sample = lesson?.sample,
               lesson?.canSwitchToDrive(update, mode: activeMode) == true {
                taskStarted = false
                lessonTurn = nil
                return switchLessonToDrive(sample)
            }
            if update.status == "blocked", update.lesson_id == lesson?.id,
               (update.workflow ?? .photoshop) == lesson?.workflow {
                let message = switch update.reason {
                case "changed": "The lesson target changed. Start again in the intended window."
                case "denied": "The handoff ended without approval."
                case "consent": "Drive consent and confirmations are required to hand over."
                case "unavailable": "That instruction is unavailable at this step. Start a new lesson to change the goal."
                default: "I couldn’t find one clear matching control in this window. Check that it’s visible and try again."
                }
                return emergencyStop(reason: message)
            }
            guard taskStarted, lesson?.accept(update) == true, let sample = lesson?.sample,
                  lessonTargetCurrent(sample), guidanceObservationIsCurrent(), let revision = lessonRevision else {
                return stop()
            }
            taskStarted = false
            lessonTurn = nil
            let done = sample.step == .completed
            if let resume = lessonResume {
                guard driveLessonEnabled, sample.matchesAfterSwitch(resume) else { return stop() }
                lessonResume = nil
                requestLessonHandoff()
                return
            }
            let showedCue = overlayController.showGuidePip(nearAXFrame: sample.frame, revision: revision,
                                                           phase: done ? .verified : .waitingForClick,
                                                           caption: sample.cue)
            guard sample.canContinue(cueShown: showedCue) else { return stop() }
            statusLine = done
                ? (sample.workflow == .photoshop ? "Photoshop reports that the background was removed."
                                                : "Verified in the same window.")
                : sample.waitingMessage
            if done {
                clearLesson()
                finishTurn(.completed, summary: statusLine)
                release(stopped: false)
                isRunning = false
                companion.finishTask(status: "completed", text: statusLine, listening: isLiveStreaming)
            } else {
                companion.transition(to: .guiding, text: statusLine)
                waitForLessonClick(sample)
            }
            overlayController.update(annotations: [], companion: companion)
        }
    }

    private var guidanceProbeIsCurrent: Bool {
        guard let probe = frameProbe else { return true }
        return windowStream?.allowsPlan(probe) == true
    }

    private func guidanceObservationIsCurrent() -> Bool {
        guard guidanceProbeIsCurrent else {
            overlayController.clearGuidance()
            return false
        }
        return true
    }

    private func validateVisualPlan() -> Bool {
        guard let probe = frameProbe else { return true }
        guard windowStream?.allowsPlan(probe) == true else {
            emergencyStop(reason: "Shared window changed during planning", interrupted: true)
            return false
        }
        return true
    }

    private func watchObservation() {
        observationWatch?.cancel()
        guard let conn = connection, activeMode != .dryRun || screenCaptureEnabled else { return }
        observationWatch = Task { [weak self] in
            var nextSample = ContinuousClock.now
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, self.connection === conn, self.taskStarted else { return }
                guard !self.nativeActionPending, let executor = self.executor else { continue }
                var invalid = executor.pollInvalidation(mode: self.activeMode)
                if !invalid, .now >= nextSample, var probe = self.frameProbe, let stream = self.windowStream {
                    nextSample = .now + .milliseconds(500)
                    invalid = !stream.owns(probe)
                    var candidate = stream.latest()
                    if !invalid, !stream.isStreaming {
                        let revision = self.observationGeneration
                        candidate = try? await stream.frame(since: Date().timeIntervalSince1970)
                        guard !Task.isCancelled, self.connection === conn, self.taskStarted,
                              !self.nativeActionPending, self.observationGeneration == revision else { continue }
                        invalid = candidate == nil || !stream.owns(probe)
                    }
                    if invalid || stream.inspectObservedPixels(&probe, fallback: candidate) {
                        executor.holdForVisualInspection()
                        invalid = true
                    } else {
                        self.frameProbe = probe
                    }
                }
                guard invalid else { continue }
                self.frameProbe = nil
                self.overlayController.clearGuidance()
                self.pendingApproval = nil
                self.takeoverDetector?.setReviewWindow(nil)
                self.editReviews.invalidate()
                self.reviewPanel.dismiss()
                self.noteTextEditFailure("observation.invalidated")
                do { try await conn.invalidateAXObservation() }
                catch {
                    guard !Task.isCancelled, self.connection === conn else { return }
                    self.emergencyStop(reason: "Could not invalidate the observation")
                    return
                }
            }
        }
    }

    private func presentReview(_ review: EditReview) {
        guard let executor, let conn = connection, let gate = authority, let turn = gate.activeRevision else { return }
        let ticket = EditReviewAdmission.Ticket(reviewID: review.reviewID, taskID: review.taskID,
            generation: generation, revision: turn, deadline: .now + .seconds(30))
        guard editReviews.offer(ticket) else { return }
        let conversation = currentTurn
        overlayController.clearGuidance()
        conversation?.pending(id: review.command.id, review: true)
        let reply: @MainActor (Bool) -> Void = { [weak self, weak detector = takeoverDetector] approved in
            guard let self, self.connection === conn, self.currentTurn === conversation, self.taskStarted,
                  let decision = self.editReviews.resolve(ticket, allow: approved, generation: self.generation,
                                                         revision: gate.activeRevision) else { return }
            detector?.setReviewWindow(nil)
            self.pendingApproval = nil
            let enabled = self.defaults.object(forKey: "canopy.confirmations") as? Bool ?? true
            let safe = self.windowStream?.consentIsCurrent ?? true
            let driveAllowed = self.activeMode != .drive || self.defaults.bool(forKey: "canopy.driveConsent")
            let fresh = decision == .approve && enabled && safe && driveAllowed
                ? executor.approveReview(review, mode: self.activeMode) : nil
            if fresh == nil {
                executor.clearReview()
                switch decision {
                case .approve: self.noteTextEditFailure("review.revalidation")
                case .decline: self.noteTextEditFailure("review.declined")
                case .expired: self.noteTextEditFailure("review.expired")
                }
                conversation?.record(id: review.command.id, kind: "Edit declined or target changed",
                                     verified: false, certainty: .notSent)
            }
            let binding = executor.currentCaptureBinding
            self.statusLine = fresh == nil ? "Edit declined or target changed" : "Verifying reviewed edit…"
            Task {
                guard gate.activeRevision == turn, self.generation == ticket.generation,
                      self.currentTurn === conversation, self.connection === conn, self.taskStarted else { return }
                do {
                    try await conn.replyToReview(review, approval: fresh, binding: fresh == nil ? nil : binding,
                                                 revision: turn, deadline: ticket.deadline)
                } catch {
                    if self.connection === conn, self.currentTurn === conversation {
                        self.emergencyStop(reason: "Could not send edit decision")
                    }
                }
            }
        }
        guard executor.beginReview(review, mode: activeMode, deadline: ticket.deadline) else {
            noteTextEditFailure("review.editor_binding")
            reply(false)
            return
        }
        guard gate.activeRevision == turn else {
            editReviews.invalidate()
            executor.clearReview()
            return
        }
        // The review already holds the server. Do not send observation.held.
        frameProbe = nil
        observationGeneration &+= 1
        windowStream?.pause()
        statusLine = "Waiting for your review"
        pendingApproval = statusLine
        companion.transition(to: .confirming, text: statusLine)
        isRunning = true
        reviewPanel.present(review, deadline: ticket.deadline, reply: reply)
        takeoverDetector?.setReviewWindow(reviewPanel.windowNumber)
    }

    private func executeServerAction(_ action: DesktopAction) async {
        guard let executor, let conn = connection, let sid = await conn.sessionID,
              connection === conn, !Task.isCancelled else { return }
        overlayController.clearGuidance()
        companion.transition(to: .acting, text: action.kind)
        overlayController.update(annotations: annotationStore.items, companion: companion)
        if activeMode == .drive && !defaults.bool(forKey: "canopy.driveConsent") {
            emergencyStop(reason: "Drive consent withdrawn")
            return
        }
        if action.id.hasPrefix("review-"), ["type", "ax_set"].contains(action.kind),
           defaults.object(forKey: "canopy.confirmations") as? Bool == false {
            noteTextEditFailure("review.confirmations_revoked")
            emergencyStop(reason: "Edit confirmations withdrawn")
            return
        }
        let runID = handoffRunID
        let conversation = currentTurn
        let actionGeneration = generation
        let gate = authority
        let revision = gate?.activeRevision
        pendingApproval = nil
        conversation?.pending(id: action.id, review: false)
        let localGoal = !external && !lastGoalText.isEmpty
        guard validateVisualPlan() else { return }
        if let frameProbe, action.permit?.frameSeq != Int(frameProbe.sequence) {
            emergencyStop(reason: "Action does not match the shared frame", interrupted: true)
            return
        }
        if action.kind == "lesson_press" || lesson != nil {
            guard activeMode == .drive, driveLessonEnabled, grant != nil,
                  let sample = lesson?.sample, lessonTargetCurrent(sample),
                  lesson?.consume(action) == true, executor.approveLessonPress(action) else {
                return emergencyStop(reason: "Missing or stale lesson approval")
            }
        }
        nativeActionPending = true
        defer {
            nativeActionPending = false
            executor.interruptedEdit = nil
        }
        frameProbe = nil
        if ["move_window", "maximize"].contains(action.kind) { windowStream?.prepareForPlacement() }
        if ["reviewed_click", "reviewed_drag"].contains(action.kind) {
            guard let detector = takeoverDetector, let gate = authority, activeMode == .drive,
                  !external, screenCaptureEnabled, detector.isMonitoring else {
                return emergencyStop(reason: "Visual review requires local Drive and screen sharing")
            }
            executor.passiveOverlayID = { [weak self] in self?.overlayController.passiveWindowID }
            executor.gestureConsent = { [weak self] in
                guard let self else { return false }
                return self.connection === conn && self.authority === gate && gate.isActive &&
                    self.screenCaptureEnabled && self.activeMode == .drive &&
                    self.defaults.bool(forKey: "canopy.driveConsent") && detector.isArmed && detector.isMonitoring
            }
            executor.reviewGesture = { [weak self, weak executor] preview in
                guard let self, let executor else { return false }
                self.pendingApproval = "Review the marked target"
                self.companion.transition(to: .confirming, text: "Review the marked target")
                defer { if self.connection === conn { self.pendingApproval = nil } }
                return await self.reviewPanel.confirmGesture(preview, detector: detector) {
                    executor.gestureConsent?() == true
                }
            }
        }
        if defaults.object(forKey: "canopy.confirmations") as? Bool != false {
            let detector = takeoverDetector
            executor.confirmAction = { [weak self] request, stillValid in
                guard let self, self.connection === conn else { return false }
                self.pendingApproval = "Waiting for your approval"
                self.companion.transition(to: .confirming, text: "Waiting for your approval")
                defer { if self.connection === conn { self.pendingApproval = nil } }
                return await self.reviewPanel.confirmAction(request, detector: detector) { [weak self] in
                    guard let self else { return false }
                    return self.connection === conn && self.authority === gate && gate?.isActive == true && stillValid() &&
                        self.defaults.object(forKey: "canopy.confirmations") as? Bool != false &&
                        (self.activeMode != .drive || self.defaults.bool(forKey: "canopy.driveConsent"))
                }
            }
        }
        defer {
            executor.confirmAction = nil
            executor.reviewGesture = nil
            executor.passiveOverlayID = nil
            executor.gestureConsent = nil
        }
        let previousWrite = authority?.lastWriteTimestamp
        pipWatch.beforeCommand(action.kind, destination: executor.observedTarget)
        let result = await executor.execute(action, sessionID: sid, mode: activeMode, grant: grant)
        let completed = Date().timeIntervalSince1970
        let lastWrite = gate?.lastWriteTimestamp
        let cutoff = lastWrite == previousWrite ? completed : (lastWrite ?? completed)
        conversation?.record(id: action.id, kind: action.kind, verified: result.verified, certainty: result.dispatchCertainty)
        if localGoal && handoffRunID == runID && generation == actionGeneration {
            recordExecutedAction(action, result: result)
            if !result.verified {
                noteTextEditFailure(result.newDocumentFailureCode ?? "dispatch." + Self.editStage(action.kind))
            }
        }
        func reconcile() async {
            guard connection === conn, !Task.isCancelled, isLiveStreaming, let gate = authority,
                  let edit = executor.interruptedEdit else { return }
            guard let receipt = edit.receipt(command: action.id, session: sid, authority: gate) else {
                emergencyStop(reason: "Interrupted edit could not be verified", interrupted: true)
                return
            }
            interruptedEdit = edit
            mediaGeneration &+= 1
            observationWatch?.cancel()
            isLiveStreaming = false
            micEnabled = false
            inputMonitor.stop()
            audio.stop()
            endSharing()
            voiceWatch?.cancel()
            voiceWatch = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
                guard self?.interruptedEdit === edit else { return }
                self?.emergencyStop(reason: "Edit confirmation timed out", interrupted: true)
            }
            do { try await conn.sendInterruptedEdit(receipt, session: sid) }
            catch { if connection === conn { emergencyStop(reason: "Could not deliver edit evidence") } }
        }
        guard connection === conn, generation == actionGeneration, currentTurn === conversation,
              authority === gate, revision != nil, gate?.activeRevision == revision,
              !Task.isCancelled else { return await reconcile() }
        if action.kind == "lesson_press", !result.verified {
            return emergencyStop(reason: "I couldn’t confirm the effect in the original window. Check it before continuing.")
        }
        if action.kind == "new_document", result.dispatchCertainty == .possiblySent {
            // The candidate never became an authorized observation. Keep the
            // unresolved creation evidence and fence the turn without AX upload.
            return emergencyStop(reason: result.message, interrupted: true)
        }
        do {
            try await observeTarget(on: conn, target: executor.targetAfter(action, result: result),
                                    allowWindowChange: result.verified && action.kind == "minimize" ||
                                        result.dispatchCertainty == .dispatched && result.changeObserved,
                                    after: action.id, capture: action.kind != "inspect" && result.ok, frameSince: cutoff)
            guard connection === conn, generation == actionGeneration, currentTurn === conversation,
                  authority === gate, gate?.activeRevision == revision,
                  !Task.isCancelled else { return await reconcile() }
            if action.kind == "new_document", result.verified, boundTarget == nil {
                noteTextEditFailure("new_document.post_action_binding")
                return emergencyStop(reason: "New TextEdit document lost its original binding", interrupted: true)
            }
            try await conn.sendActionResult(id: action.id, result: result)
            if ["reviewed_click", "reviewed_drag"].contains(action.kind),
               result.dispatchCertainty == .possiblySent, connection === conn {
                emergencyStop(reason: "Visual effect uncertain. Check the window before continuing.", interrupted: true)
            }
        } catch {
            if error is CancellationError, authority?.isActive == false, executor.interruptedEdit != nil {
                await reconcile()
            } else if connection === conn, currentTurn === conversation {
                noteTextEditFailure("dispatch.verification_delivery")
                emergencyStop(reason: "Could not deliver verification")
            }
        }
    }

    private static func editStage(_ kind: String) -> String {
        switch kind {
        case "open": "activate"
        case "new_document": "new_document"
        case "type", "ax_set": "insert"
        default: "unexpected_action"
        }
    }

    func recordExecutedAction(_ action: DesktopAction, result: DesktopResult) {
        recordActionProgress(
            id: action.id,
            kind: action.kind,
            verified: result.verified,
            certainty: result.dispatchCertainty,
            evidence: result.evidence,
            message: result.message
        )
    }

    func recordActionProgress(
        id: String,
        kind: String,
        verified: Bool,
        certainty: DispatchCertainty,
        evidence: String,
        message: String
    ) {
        let target = observedBundle ?? ""
        handoffTarget = observedBundle ?? handoffTarget
        let summary = handoffDetail(evidence.isEmpty ? message : evidence)
        if verified {
            verifiedActions.append(ClaudeHandoffActionRecord(
                actionID: id,
                action: kind,
                target: target,
                status: "verified",
                evidence: summary
            ))
        } else if certainty == .dispatched {
            unresolvedActions.append(ClaudeHandoffActionRecord(
                actionID: id,
                action: kind,
                target: target,
                status: "dispatched_not_verified",
                evidence: summary
            ))
        } else if certainty != .notSent {
            unresolvedActions.append(ClaudeHandoffActionRecord(
                actionID: id,
                action: kind,
                target: target,
                status: "unresolved",
                evidence: summary
            ))
        }
    }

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
