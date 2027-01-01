import AppKit
import CanopyBrainClient
import Combine
import SwiftUI

/// Runs the first task in Pip's real panel, in the app the user had open before.
@MainActor
protocol FirstTaskRunning {
    /// False when nothing could be started.
    func start(_ request: OnboardingRequest) async -> Bool
    func stop()
}

/// Connects the introduction to the real app. `Preferences.step` is the only record of
/// progress. Showing the introduction again keeps its place in memory and changes nothing saved.
@MainActor
final class OnboardingHost: ObservableObject {
    @Published private(set) var screen = OnboardingScreen()
    @Published var keyRequest: KeyRequest?
    @Published var problem: String?

    struct KeyRequest: Identifiable, Equatable {
        /// Nil lets the user pick the company first.
        var company: String?
        var id: String { company ?? "" }
    }

    var close: () -> Void = {}
    var reopen: () -> Void = {}
    var openSettings: () -> Void = {}
    var openVoice: () -> Void = {}
    var openURL: (URL) -> Void = { NSWorkspace.shared.open($0) }

    private let session: LiveSessionController
    fileprivate let connections: ModelConnections
    let permissions: PermissionWatcher
    private let store: OnboardingStore
    private let runner: any FirstTaskRunning
    private let shortcut: () -> AssistantShortcut?
    /// The introduction was already finished or skipped and the user asked to see it again.
    private let again: Bool
    private var step: OnboardingStep
    private var asking: String?
    private var ended = false
    private var choices: AppChoices?
    private var shortcutController: AssistantShortcutController?
    private var activate: () -> Void = {}

    func configureActivation(choices: AppChoices, shortcut: AssistantShortcutController, start: @escaping () -> Void) {
        self.choices = choices
        shortcutController = shortcut
        activate = start
        for source in [choices.objectWillChange, shortcut.objectWillChange, session.voiceChoice.objectWillChange] {
            source.sink { [weak self] _ in Task { @MainActor in self?.refresh() } }.store(in: &changes)
        }
        refresh()
    }
    private var starting: Task<Void, Never>?
    private var pending: OnboardingRequest?
    private var phase = OnboardingTask.Phase.choosing
    private var changes: Set<AnyCancellable> = []

    init(session: LiveSessionController, connections: ModelConnections, permissions: PermissionWatcher,
         store: OnboardingStore, runner: any FirstTaskRunning, startingAt place: OnboardingStep? = nil,
         shortcut: @escaping () -> AssistantShortcut? = { nil }) {
        self.session = session
        self.connections = connections
        self.permissions = permissions
        self.store = store
        self.runner = runner
        self.shortcut = shortcut
        again = session.preferences.value.step == .finished
        step = place ?? OnboardingStep(session.preferences.value.step)
        for change in [session.objectWillChange.eraseToAnyPublisher(), connections.objectWillChange.eraseToAnyPublisher(),
                       permissions.objectWillChange.eraseToAnyPublisher()] {
            // The new value is readable only after this turn.
            change.sink { [weak self] _ in Task { @MainActor in self?.refresh() } }.store(in: &changes)
        }
        if !again && (step == .permissions || step == .firstTask) {
            connections.look()
        }
        refresh()
    }

    /// Opens at launch only when the introduction was never finished, or once after Reopen Canopy.
    static func placeAtLaunch(preferences: Preferences, store: OnboardingStore) -> OnboardingStep? {
        store.placeAtLaunch(preferences: preferences)
    }

    func refresh() {
        var next = OnboardingScreen(step: step)
        next.models = models
        if step == .permissions || step == .firstTask { next.savedModelState = savedModelState }
        next.permissions = .init(accessibility: permissions.state(.accessibility), screenRecording: permissions.state(.screenRecording))
        if !next.permissions.accessibility.isAllowed, pending != nil {
            pending = nil
            phase = .choosing
        }
        next.permissions.microphone = permissions.state(.microphone)
        next.registeredShortcut = shortcut()
        next.preferredShortcut = shortcutController?.preferred ?? next.registeredShortcut ?? .controlSpace
        next.shortcutStatus = shortcutController?.status ?? ""
        next.listenOnOpen = choices?.listenOnOpen ?? false
        next.whisperReady = session.voiceChoice.liveRoute() != nil
        next.replay = again
        if again { next.savedModelName = session.preferredPlannerModel.map { ModelIdentity($0).name } }
        if case .task(let shown) = phase, session.taskView.request == shown.request, session.taskView.started != nil { phase = .task(session.taskView) }
        if case .inputMonitoring = phase {
            let state = permissions.state(.inputMonitoring)
            // Allowed now. Start stays the user's own press.
            phase = state == .allowed ? .choosing : .inputMonitoring(state)
        }
        // Turned on in Settings. Start stays the user's own press.
        if phase == .needsPointer, session.preferences.effective.driveConsent { phase = .choosing }
        next.task = OnboardingTask(phase: phase, hasAccessibility: next.permissions.accessibility.isAllowed,
                                   hasModel: session.hasPlannerModel && !session.needsOnlineConfirmation)
        if next != screen { screen = next }
    }

    private var models: OnboardingModels {
        var models = OnboardingModels(asking: asking, failed: connections.failed)
        models.clients = connections.clients.states
        switch connections.search {
        case .looking: models.search = .looking
        case .failed: models.search = .couldNotLook
        case .found:
            let rows = connections.entries.map {
                var row = $0.row
                if row.state == .working {
                    let selected = session.preferredPlannerModel
                    let matches = $0.selection.map { $0 == selected } ?? (selected?.providerSpec == row.id)
                    if !matches || connections.isChecking || session.needsOnlineConfirmation || $0.toolsUnverified {
                        row.state = .found
                    }
                }
                return OnboardingChoice(row: row, kind: $0.kind, model: $0.model, charge: $0.charge, note: $0.note,
                                        stage: connections.signInStages[row.id],
                                        signInProblem: connections.signInProblems[row.id], signedIn: $0.signedIn)
            }
            models.search = rows.isEmpty ? .nothingFound : .found(rows)
        }
        return models
    }

    // MARK: Actions

    func send(_ action: OnboardingAction) {
        guard !ended else { return }
        defer { refresh() }
        if again {
            switch action {
            case .next, .back, .activate, .reopenCanopy, .recheckAccess, .openSystemSettings, .openSettings, .openVoice: break
            default: return
            }
        }
        switch action {
        case .next:
            guard step != .firstTask else { return }
            if step == .model && !again && !models.canContinue { return }
            if step == .permissions && !canAdvance() { return }
            go(OnboardingStep(rawValue: step.rawValue + 1) ?? step)
        case .activate:
            guard screen.showsActivation else { return }
            guard canAdvance() else { return }
            end(start: !again)
        case .selectShortcut(let choice):
            guard screen.showsActivation else { return }
            shortcutController?.select(choice)
        case .listenOnOpen(let enabled):
            guard screen.showsActivation else { return }
            if enabled {
                permissions.refresh()
                guard permissions.state(.microphone).isAllowed, session.voiceChoice.liveRoute() != nil else { return }
            }
            choices?.setListenOnOpen(enabled)
            if !enabled { session.cancelPendingLaunchListening() }
        case .back:
            guard !screen.task.isRunning else { return }
            phase = .choosing
            pending = nil
            go(OnboardingStep(rawValue: step.rawValue - 1) ?? step)
        case .skipSetup: return
        case .finish:
            guard step == .firstTask, !screen.task.isRunning else { return }
            phase = .choosing
            pending = nil
        case .lookAgain: connections.look()
        case .getOllama:
            connections.willGetTool()
            openURL(ModelHelp.ollama)
        case .signIn(let id): connections.connect(id)
        case .client(let app, let action): connections.sendToClient(app, action) { openURL($0) }
        case .cancelSignIn(let id): connections.cancelSignIn(id)
        case .openSignInPage(let id): if let page = connections.signInPage(id) { openURL(page) }
        case .useSignInCode(let id): connections.useCode(id)
        case .howToGet(let id), .howToStart(let id):
            connections.willGetTool()
            openURL(ModelHelp.page(for: id))
        case .addKey(let id): keyRequest = KeyRequest(company: id.flatMap { KeySheet.companies.contains($0) ? $0 : connections.entry($0)?.keyCompany })
        case .choose(let id):
            connections.failed = nil
            guard let entry = connections.entry(id), entry.canUse else { return }
            if connections.requiresClaudeSDKDisconnect(id) { problem = LiveSessionController.claudeSDKDisconnectMessage }
            else if entry.company == nil { connections.use(id, agreed: false) }
            else { asking = id }
        case .use(let id, _):
            // Only the model on the open sheet counts.
            guard asking == id else { return }
            asking = nil
            if connections.requiresClaudeSDKDisconnect(id) { problem = LiveSessionController.claudeSDKDisconnectMessage }
            else { connections.use(id, agreed: true) }
        case .cancelUse: asking = nil
        case .showProblem(let id): connections.failed = id
        case .tryAgain(let id):
            connections.failed = nil
            if connections.canRetry(id) { connections.retry(id) }
            else if ModelAccountCheck(rawValue: id) != nil, connections.entry(id)?.toolsUnverified == false { connections.connect(id) }
            else { connections.look() }
        case .keepWaiting: break
        case .stopCheck: connections.stopCheck()
        case .chooseAnother: connections.failed = nil
        case .recheckAccess: permissions.refresh()
        case .allow(let permission): Task { await permissions.ask(permission) }
        case .openSystemSettings(let permission): openURL(permission.systemSettingsURL)
        case .reopenCanopy: comeBack()
        case .start(let request):
            guard phase == .choosing, canStartFirstTask() else { return }
            begin(request)
        case .allowPointer:
            guard phase == .askingPointer, pending != nil, canStartFirstTask() else { return }
            guard session.preferences.update({ $0.driveConsent = true; $0.pointerAnswered = true }) else {
                problem = "Canopy couldn’t save your choice. Nothing was changed."
                return
            }
            // Return to explicit Start with the original draft selected; never auto-start on access choice.
            pending = nil
            phase = .choosing
        case .declinePointer:
            guard phase == .askingPointer else { return }
            // Remembered, so the question comes once. It never turns the pointer on.
            guard session.preferences.update({ $0.pointerAnswered = true }) else {
                problem = "Canopy couldn’t save your choice. Nothing was changed."
                return
            }
            pending = nil
            phase = .choosing
        case .openSettings: openSettings()
        case .stopTask:
            if let starting {
                starting.cancel()
                self.starting = nil
                if case .task(let shown) = phase {
                    phase = .task(TaskView(request: shown.request, state: .ended(.stopped)))
                }
            }
            runner.stop()
        case .tryAnotherTask:
            pending = nil
            phase = .choosing
        case .openVoice: openVoice()
        case .fixModel: go(.model)
        case .fixAccessibility: go(.permissions)
        }
    }

    private var savedModelState: OnboardingScreen.SavedModelState {
        if again { return .ready }
        if connections.isLooking(at: session.preferredPlannerModel) { return .checking }
        guard let selected = session.preferredPlannerModel, !session.needsOnlineConfirmation,
              session.preferences.value.setupCheckedModel == selected.providerSpec,
              connections.hasSetupModel(selected) else { return .unavailable }
        return .ready
    }

    // Recheck at dispatch because a key can disappear after the view was drawn.
    private func canAdvance() -> Bool {
        switch savedModelState {
        case .checking: return false
        case .ready: return true
        case .unavailable:
            go(.model)
            if problem == nil {
                problem = "Canopy couldn’t confirm your saved model. Check the connection or choose another model."
            }
            return false
        }
    }

    private func go(_ next: OnboardingStep) {
        let stepBeforeMove = step
        step = next
        asking = nil
        guard !again else { return }
        connections.failed = nil
        if next == .model, !connections.discovering { connections.look() }
        let checked = session.preferredPlannerModel?.providerSpec
        if !session.preferences.update({
            if stepBeforeMove == .model && next == .permissions { $0.setupCheckedModel = checked }
            $0.step = Preferences.Step(next)
            if next == .firstTask { $0.reviewedSetupAccess = true }
        }) {
            problem = "Canopy couldn’t save your place. You can go on, but it may start again next time."
        }
    }

    private func end(start: Bool = false) {
        if !again { connections.stopCheck() }
        if !again, !session.preferences.update({ $0.step = .finished }) {
            problem = "Canopy couldn’t save that you finished. Nothing else was changed. Try again."
            return
        }
        ended = true
        close()
        if start { activate() }
    }

    /// macOS needs a restart. An unfinished introduction comes back by itself.
    private func comeBack() {
        if again {
            var state = OnboardingState()
            state.finish()
            state.go(to: step)
            state.willReopen()
            guard store.save(state) else {
                problem = "Canopy couldn’t save your place. Reopen the introduction from General after restarting."
                return
            }
        }
        reopen()
    }

    func testAndUseKey(_ candidate: APIKeyCandidate, _ key: String) async -> String? {
        guard !again, !ended, step == .model, keyRequest != nil else { return "Open Intelligence settings to change your model." }
        return await connections.testAndUse(candidate, key: key)
    }

    // MARK: First task

    private func canStartFirstTask() -> Bool {
        permissions.refresh()
        return permissions.state(.accessibility).isAllowed
    }

    private func begin(_ request: OnboardingRequest) {
        pending = request
        let saved = session.preferences.value
        if request.mode == .act, !saved.driveConsent, saved.pointerAnswered == true, request.needsPointer {
            // Already answered, so this explains and never asks again.
            pending = nil
            phase = .needsPointer
            return
        }
        if request.mode == .act, saved.driveConsent || saved.pointerAnswered != true {
            guard saved.driveConsent else {
                phase = .askingPointer
                return
            }
            guard permissions.snapshot.inputMonitoring else {
                pending = nil
                phase = .inputMonitoring(permissions.state(.inputMonitoring))
                return
            }
        }
        pending = nil
        let waiting = TaskView(request: request.text, state: .looking)
        phase = .task(waiting)
        starting?.cancel()
        starting = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            let started = await self.runner.start(request)
            guard !Task.isCancelled else { return }
            self.starting = nil
            if !started, self.phase == .task(waiting) {
                self.phase = .task(TaskView(request: request.text, state: .ended(.notPossible("Canopy couldn’t start this task. Nothing was changed."))))
            }
            self.refresh()
        }
    }
}

enum ModelHelp {
    static let ollama = URL(string: "https://ollama.com/download")!

    static func page(for id: String) -> URL {
        let pages = ["ollama-local": "https://docs.ollama.com/quickstart", "lmstudio-local": "https://lmstudio.ai/docs/developer/core/server",
                     "vllm-local": "https://docs.vllm.ai", "codex-app-server": "https://developers.openai.com/codex/cli",
                     "antigravity-acp": "https://antigravity.google"]
        return URL(string: pages[id] ?? "https://ollama.com/download")!
    }
}

@MainActor
struct PanelTaskRunner: FirstTaskRunning {
    let session: LiveSessionController
    let showPanel: () -> Void
    /// The app the user had open before Canopy came forward.
    let lastApp: () -> NSRunningApplication?

    func start(_ request: OnboardingRequest) async -> Bool {
        guard canSubmit(request) else { return false }
        session.selectMode(request.mode == .guide ? .guide : .drive)
        showPanel()
        // Canopy's own window is in front, and Pip never works in Canopy.
        let app = lastApp() ?? NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first
        app?.activate()
        for _ in 0..<20 where session.foreground() == nil {
            do { try await Task.sleep(for: .milliseconds(100)) }
            catch { return false }
        }
        return submit(request)
    }

    func submit(_ request: OnboardingRequest) -> Bool {
        guard canSubmit(request) else { return false }
        return session.draft.withIntroductionRequest(request.text) {
            session.draft.readyToSubmit(isPrivate: session.conversations.isPrivate) && session.submitDraft()
        }
    }

    private func canSubmit(_ request: OnboardingRequest) -> Bool {
        // Onboarding waits for a task, while the composer also accepts local replies.
        !Task.isCancelled && !session.isRunning && !LiveSessionController.isLocalMemoryQuery(request.text)
    }

    func stop() {
        session.stopTask(
            stopTiming: .init(inputMs: ResponseTiming.currentUserInputEventMs(), surface: .onboarding)
        )
    }
}

struct OnboardingHostView: View {
    @ObservedObject var host: OnboardingHost

    var body: some View {
        OnboardingFlow(screen: host.screen, send: host.send)
            .environment(\.modelManagement, ModelManagement(connections: host.connections))
            .sheet(item: $host.keyRequest) { KeySheet(company: $0.company, save: host.testAndUseKey) }
            .alert("Setup needs attention", isPresented: Binding(get: { host.problem != nil }, set: { if !$0 { host.problem = nil } })) {
                Button("OK") {}
            } message: { Text(host.problem ?? "") }
            .task { await host.permissions.watch() }
            .onAppear { if host.screen.step == .model { host.send(.lookAgain) } }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if host.screen.step == .model { host.connections.userReturned() }
            }
    }
}
