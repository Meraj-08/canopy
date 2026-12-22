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

    let draft = GoalDraft()
    let conversations: ConversationStore
    let appNotes: AppNotes
    let reviewedVoice = VoiceSession()
    let voiceChoice: VoiceChoice
    var requestedVoice: VoiceRoute?
    @Published var voiceDraftReview = VoiceDraftReview()
    var voiceDraftBinding: VoiceDraftBinding?
    var removeVoiceDraftFocus: (() -> Void)?
    var voiceDraftActivationObserver: NSObjectProtocol?
    static let voiceDraftPrompt = "Review the voice suggestion or type your request."
    static let voiceDraftRetry = "I couldn’t verify the words. Repeat after “Canopy” or type your request."
    var interruptedEdit: InterruptedEdit?
    var voiceWatch: Task<Void, Never>?
    var lastAudio = ContinuousClock.now
    var confirmedVoice: VoiceRoute? { isLiveStreaming ? requestedVoice : nil }
    var workspaceRecording = false
    let inputMonitor = VoiceInputDeviceMonitor()
    var currentTurn: ConversationTurn?
    var onTaskFinished: ((ConversationTurn, ConversationEntry.Status) -> Void)?
    var editReviews = EditReviewAdmission()
    @Published var textEditFirstFailure: String?
    var tracingTextEdit = false
    static let textEditLog = Logger(subsystem: "dev.canopy.Canopy", category: "TextEditEntry")
    @Published var activeEntryID: UUID?
    @Published var pendingApproval: String?
    @Published var targetBundle: String?
    @Published var contextRevision = 0
    var activeRequest: String? {
        guard isRunning, let activeEntryID else { return nil }
        return conversations.selectedConversation?.entries.first {
            $0.id == activeEntryID && $0.status == .running
        }?.goal
    }
    var canRecord: Bool {
        hudVisible != false && draft.pendingTranscript == nil && !isRunning && !liveEnabled && !nativeActionPending && !reviewedVoice.isActive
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

    let unresolvedIntentPanel = UnresolvedIntentPanel()

    @Published var isRunning: Bool = false { didSet { if isRunning { writtenHints.cancel() } } }
    @Published var isLiveStreaming: Bool = false
    @Published var activeMode: BrainExecutionMode = .dryRun
    @Published var micEnabled = false
    @Published var screenCaptureEnabled = false
    var liveEnabled: Bool { micEnabled || screenCaptureEnabled }
    @Published var taskSteps: [TaskStep] = []
    @Published var drivePause = DrivePause()
    var pausedTask: UUID? { drivePause.id }
    private var lockObserver: AnyCancellable?
    var pauseExpiry: Task<Void, Never>?

    @Published var pendingAppChoice: PendingAppChoice?
    @Published var pendingCorrection: String?
    var progressID: UUID?
    var progressConversation: UUID?
    var progressPrivate = false
    var showsTaskSteps: Bool {
        !taskSteps.isEmpty && progressConversation == conversations.selectedID &&
            progressPrivate == conversations.isPrivate && (isRunning || pausedTask != nil)
    }

    @Published var statusLine: String = "Ready"
    @Published var costBasis: BudgetReport.CostBasis?
    @Published var spentUSD: Double = 0.0
    @Published var maxUSD: Double = 2.0 {
        didSet { if maxUSD != oldValue { pendingReply?.cancel() } }
    }
    @Published var redactionCount: Int = 0
    @Published var connectionState: BrainConnectionState = .disconnected

    let plannerCatalog = PlannerModelCatalog()
    let claudeExternalAgent = ClaudeExternalAgentController()
    @Published var lastGoalText: String = ""
    @Published var verifiedActions: [ClaudeHandoffActionRecord] = []
    @Published var unresolvedActions: [ClaudeHandoffActionRecord] = []
    var pendingReply: Task<ModelReplyProof, Error>?
    @Published var sharingRevision = UUID() {
        didSet { pendingReply?.cancel() }
    }
    @Published var preferredPlannerModel: PlannerModelSelection? {
        didSet { if preferredPlannerModel != oldValue { revokeTextChoice() } }
    }
    @Published var plannerFallback: PlannerModelSelection?
    @Published var connectedProviders: [String] = []

    var configuredProviderChain: String {
        // An explicit choice supersedes the compatibility chain, including
        // when a session is constructed before a malformed choice is repaired.
        guard defaults.object(forKey: "canopy.preferredPlannerModel") == nil else { return "" }
        return PlannerModelSelection.runtimeChain(defaults.string(forKey: "canopy.providerChain"))
    }

    @Published var plannerSwitch = PlannerSwitchState()
    @Published var plannerSelectionError: String?
    @Published var plannerCatalogStatus: String?
    var plannerSwitchSupported = false

    let reviewPanel = EditReviewPanel()
    let defaults: UserDefaults
    let processManager: BrainProcessManager
    let foreground: @MainActor () -> DesktopTarget?
    let brainRoot: URL?
    let pythonExecutable: String?
    let port: Int
    var connection: BrainConnection?
    var windowStream: WindowFrameStream?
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
    private let reviewStop = LiveCGEventDriver()
    let keychain: any SecretStoring

    var annotationStore = AnnotationStore()
    @Published var companion = CompanionModel()
    // nil retains the legacy standalone overlay until a HUD host takes ownership.
    var hudVisible: Bool?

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

    func canStart(_ mode: BrainExecutionMode, target: DesktopTarget?) -> Bool {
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
    var executor: DesktopActionExecutor?
    var authority: LiveExecutionAuthority?
    var takeoverDetector: HumanTakeoverDetector?
    @Published var boundTarget: DesktopTarget?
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
            (activeMode == .background || foreground() == boundTarget)
    }
    var connectedMode: BrainExecutionMode?
    var connectionAttempt: Task<Void, Error>?
    var generation = 0
    @Published var taskStarted = false
    var mediaGeneration = 0
    var screenGeneration = 0
    var observationGeneration = 0
    var observationWatch: Task<Void, Never>?
    @Published var nativeActionPending = false
    var handoffRunID = UUID()
    var handoffMode: BrainExecutionMode?
    var handoffTarget: String?
    var handoffSummary = ""

    var frameProbe: WindowPlanProbe?
    var eventLoopTask: Task<Void, Never>?
    var goalPort: LocalGoalPort?
    let staticMCPPairs: Set<String>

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
        if activeTextChoice == nil { revokeTextChoice() }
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

    // A live model switch can leave a child on a different provider even when
    // its original launch arguments match. Recreate it only on the next request.
    var requiresFreshSetupPlan = false

    var pendingProviderManagedBilling = false

    var grant: ExecutionBroker.Grant?
    var external = false

    func selectMode(_ mode: BrainExecutionMode) {
        guard mode != activeMode else { return }
        emergencyStop(reason: "Changing mode")
        activeMode = mode
    }

    // MARK: - Private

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
}
