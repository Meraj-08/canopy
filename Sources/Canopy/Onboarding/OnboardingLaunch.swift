import AppKit
import Combine
import CanopyBrainClient
import SwiftUI

@MainActor
final class OnboardingLaunch: ObservableObject {
    @Published var screen = OnboardingScreen()
    private let store: OnboardingStore
    private(set) var state: OnboardingState
    let session: LiveSessionController
    private let snapshot: () -> PermissionSnapshot
    private var asked = Set<CanopyPermission>()
    private var pending: OnboardingRequest?
    private var entry: UUID?
    private var progress: AnyCancellable?
    var close: () -> Void = {}
    var settings: () -> Void = {}
    var reopen: () -> Void = {}
    var lookup: ((ModelAccountCheck?, ModelAccountCheck?) async throws -> ModelConnectionReport)?
    // Only an independently authenticated fixed-sentence check can provide this result.
    // Keep task preferences out of the provider request.
    var checkReply: ((PlannerModelSelection, UUID, Bool) async throws -> (model: PlannerModelSelection, id: UUID))?
    var agreement: OnboardingChoice?
    var agreementRevision: UUID?
    var scan: Task<Void, Never>?
    var scanID = UUID()
    var verifiedRevision: UUID?

    private func validateModel() {
        guard screen.task.hasModel else { return }
        if verifiedRevision != session.sharingRevision ||
            (session.preferredPlannerModel.flatMap(ModelTextChoice.company(for:)) != nil &&
             session.activeTextChoice == nil) {
            screen.task.hasModel = false
        }
    }

    // Called before constructing the session, which reads compatibility keys.
    static func prepare(defaults: UserDefaults, prior: Bool, manual: Bool = false) -> OnboardingState? {
        let store = OnboardingStore(defaults: defaults)
        let saved = store.load()
        let preferences = Preferences(defaults: defaults, hasPriorData: prior)
        guard !preferences.unreadable else { return nil }
        var state: OnboardingState
        switch saved {
        case .state(let existing): state = existing
        case .unreadable: return nil
        case .nothing:
            let step = preferences.value.step
            let page: String? = switch step {
            case .meet, .finished: nil
            case .model: "agent"
            case .permissions: "permissions"
            case .firstTask: "practice"
            }
            state = OnboardingState(earlier: .init(completed: step == .finished, openPage: page))
        }
        if manual { state.showAgain() }
        let show = manual || state.opensAtLaunch
        state.didOpen()
        guard store.save(state), show else { return nil }
        return state
    }

    init(state: OnboardingState, session: LiveSessionController,
         snapshot: @escaping () -> PermissionSnapshot = { PermissionManager.currentSnapshot() }) {
        self.state = state
        self.session = session
        self.snapshot = snapshot
        store = OnboardingStore(defaults: session.defaults)
        screen.task.hasModel = false
        screen.step = state.step
        refresh()
    }

    func refresh() {
        validateModel()
        let current = snapshot()
        let history = PermissionGrantHistory(defaults: store.defaults)
        func permission(_ kind: CanopyPermission) -> OnboardingPermission {
            if current.isGranted(kind) {
                return kind == .accessibility && current.accessibilityChosenAppsOnly ? .chosenAppsOnly : .allowed
            }
            if history.belongsToOlderBuild(kind, in: current) { return .olderCopy }
            return asked.contains(kind) ? .waiting : .missing
        }
        screen.permissions.accessibility = permission(.accessibility)
        screen.permissions.screenRecording = permission(.screenRecording)
        screen.task.hasAccessibility = current.accessibility
        if case .inputMonitoring = screen.task.phase {
            // Never run from a permission callback. Start must be explicit again.
            if current.inputMonitoring { pending = nil }
            screen.task.phase = current.inputMonitoring ? .choosing : .inputMonitoring(permission(.inputMonitoring))
        }
    }

    func dismiss() {
        cancelScan()
        progress = nil
        pending = nil
    }

    func send(_ action: OnboardingAction) {
        switch action {
        case .next, .back, .skipSetup, .finish, .fixAccessibility, .reopenCanopy:
            guard entry == nil else { return }
            if action == .reopenCanopy && (session.isRunning || session.liveEnabled) { return }
            var next = state
            switch action {
            case .next: next.next()
            case .back: next.back()
            case .skipSetup: next.skip()
            case .finish: next.finish()
            case .fixAccessibility: next.go(to: .permissions)
            case .reopenCanopy: next.willReopen()
            default: return
            }
            guard store.save(next) else { return }
            state = next
            dismiss()
            if action == .reopenCanopy { reopen(); return }
            if action == .finish || action == .skipSetup {
                Preferences(defaults: store.defaults).update { $0.step = .finished }
                close()
                return
            }
            screen.step = next.step
            screen.task.phase = .choosing
            refresh()
            if next.step == .model { discover() }
        case .allow(let kind), .openSystemSettings(let kind):
            guard (state.step == .permissions && [.screenRecording, .accessibility].contains(kind)) ||
                (kind == .inputMonitoring && pending != nil && state.step == .firstTask) else { return }
            if action == .openSystemSettings(kind) {
                NSWorkspace.shared.open(kind.systemSettingsURL)
                return
            }
            guard asked.insert(kind).inserted else { return }
            let revision = scanID
            Task { [weak self] in
                guard self?.scanID == revision else { return }
                await PermissionManager.ask(for: kind)
                self?.refresh()
            }
        case .start(let request):
            guard state.step == .firstTask, screen.task.phase == .choosing, entry == nil else { return }
            refresh()
            guard screen.task.hasAccessibility, !request.text.isEmpty,
                  request.mode == .act || (request.mode == .guide && screen.task.hasModel) else { return }
            guard RequestGuard.allows(request.text) else { block(.secretInRequest); return }
            pending = request
            if request.mode == .act && !store.defaults.bool(forKey: "canopy.driveConsent") {
                screen.task.phase = .askingPointer
            } else { submit(request) }
        case .allowPointer:
            guard screen.task.phase == .askingPointer, let pending,
                  Preferences(defaults: store.defaults).update({ $0.driveConsent = true }) else { return }
            submit(pending)
        case .declinePointer, .tryAnotherTask:
            guard entry == nil else { return }
            pending = nil
            screen.task.phase = .choosing
        case .stopTask:
            if let entry, session.currentTurn?.entryID == entry { session.emergencyStop() }
        default:
            if state.step == .model { modelAction(action) }
        }
    }

    private func block(_ reason: Blocker) {
        pending = nil
        screen.task.phase = .task(TaskView(state: .ended(.notPossible("Couldn’t start this task.")), blocker: reason))
    }

    private func submit(_ request: OnboardingRequest) {
        let current = snapshot()
        guard current.accessibility else { block(.noAccessibility); return }
        if request.mode == .act && !current.inputMonitoring {
            screen.task.phase = .inputMonitoring(.missing)
            return
        }
        pending = nil
        guard session.canRecord, session.draft.text.isEmpty, session.currentTurn == nil,
              !session.external, session.grant == nil else { block(.busy); return }
        validateModel()
        guard screen.task.hasModel || (session.preferredPlannerModel == nil &&
              session.configuredProviderChain.isEmpty && session.connectedProviders.isEmpty &&
              session.plannerFallback == nil) else { block(.noModel); return }
        guard session.sendCommand(request.text, mode: request.mode == .act ? .drive : .guide),
              let id = session.currentTurn?.entryID else { block(.noWindow); return }
        entry = id
        screen.task.phase = .task(TaskView(request: request.text, started: Date(), state: .working))
        progress = session.conversations.objectWillChange.sink { [weak self] in
            // Read after @Published installed the new history.
            Task { @MainActor in self?.updateProgress(id) }
        }
    }

    private func updateProgress(_ id: UUID) {
        guard id == entry, case .task(var view) = screen.task.phase else { return }
        guard let item = session.conversations.selectedConversation?.entries.first(where: { $0.id == id }) else {
            entry = nil
            block(.noWindow)
            progress = nil
            return
        }
        view.steps = item.steps.enumerated().map { index, step in
            let mark: StepMark = switch step.verification {
            case .pending: .working
            case .sent: .sent
            case .verified: .checked
            case .refused: .failed
            case .uncertain: .unsure
            }
            return TaskStepItem(id: index, text: step.summary, mark: mark)
        }
        if item.status != .running {
            entry = nil
            let end: TaskEnd = switch item.status {
            case .stopped: .stopped
            case .interrupted: .takenOver
            case .uncertain: .mayHaveChanged
            case .sent: .sentNotChecked
            case .completed where !item.steps.isEmpty && item.steps.allSatisfy({ $0.verification == .verified }):
                .checked("Checked the result.")
            case .completed, .preview: .sentNotChecked
            default: .notPossible("Couldn’t finish this task.")
            }
            view.state = .ended(end)
        }
        screen.task.phase = .task(view)
        if entry == nil { progress = nil }
    }
}

struct OnboardingHost: View {
    @ObservedObject var launch: OnboardingLaunch
    var body: some View {
        OnboardingFlow(screen: launch.screen, send: launch.send)
    }
}
