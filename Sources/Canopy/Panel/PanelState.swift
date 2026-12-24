import CanopyBrainClient
import CanopyCore
import SwiftUI

/// Local-only choices when more than one installed app matches the name the user gave.
///
/// Mirrors `CanopyBrainClient.AmbiguousAppChoice` (`id`, `requested`, `candidates`)
/// as transient panel-only state: never stored in `TaskView`, History, logs, or sent
/// to any model. Preserves exact zero-based indices for `session.chooseApp(id:index:)`.
struct PanelAppChoice: Identifiable, Equatable, Sendable {
    static let limit = 5

    struct Option: Equatable, Sendable {
        let index: Int
        let name: String
    }

    let id: UUID
    let requested: String
    /// Raw candidate list (at most five), preserving zero-based positions from the session.
    let candidates: [String]
    /// Non-empty display options paired with their original zero-based index.
    let options: [Option]

    init?(id: UUID = UUID(), requested: String, candidates: [String]) {
        let trimmedRequest = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = Array(candidates.prefix(Self.limit))
        var seen = Set<String>()
        var options: [Option] = []
        for (index, raw) in bounded.enumerated() {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            options.append(Option(index: index, name: name))
        }
        guard !trimmedRequest.isEmpty, options.count >= 2 else { return nil }
        self.id = id
        self.requested = trimmedRequest
        self.candidates = bounded
        self.options = options
    }
}

/// Everything the panel and the menu bar popover draw. Only shared types and
/// facts the session really has.
struct PanelState: Equatable {
    var task = TaskView()
    /// The model Pip uses. Nil when none is connected.
    var model: ModelRow?
    /// A working model on this Mac that the user could change to. Nil hides the offer.
    var localModel: ModelRow?
    /// Every company that may receive a task, including fallbacks. Empty means
    /// the selected model's company, or none when the model stays on this Mac.
    var recipients: [String] = []
    /// Transient local-only app choices from the session. Never persisted.
    var ambiguousApp: PanelAppChoice?
    /// False hides the microphone.
    var canSpeak = false
    var isListening = false
    /// The user asked to stop. The task stays in its running state until the
    /// session reports that it stopped. A pending stop is not "Stopped".
    var stopPending = false
    /// The user asked for live voice guiding, which is off. Not a session blocker:
    /// the screen shows the section 3.9 message from this flag alone.
    var liveVoiceAsked = false

    /// Companies a task may be sent to. The host fills `recipients` from the
    /// connected providers, including fallbacks. One name is never enough when
    /// more than one company can receive the task.
    var companies: [String] {
        var seen = Set<String>()
        var names: [String] = []
        let given = recipients.isEmpty ? [model?.company].compactMap { $0 } : recipients
        for raw in given {
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { continue }
            names.append(name)
        }
        return names
    }
}

/// What the user asked for. The owner handles every case, so no control can
/// do nothing. A request, a correction and an answer are all `submit`.
///
/// This screen does not call the session or write `UserDefaults`. The host
/// uses the one `LiveSessionController` on `CanopyAppDelegate.liveSession` and
/// its shared `preferences`. It reads `taskView` (and the same facts on
/// `taskState` and `blocker`), `hasPlannerModel`, `plannerLocalOnly`,
/// `needsOnlineConfirmation` and `connectedProviders`. An empty provider list
/// is direct commands only (`model == nil`). Saved choices go through
/// `preferences.update` only. `startFresh()` is only for explicit recovery.
/// Model changes use `selectPlannerModel(_:allowProviderManagedBilling:)` and
/// `plannerPrivacyChanged()`. A request uses `submitDraft()`. A stop sets
/// `stopPending` and stays on the running screen until `taskView` reports it.
enum PanelAction: Equatable {
    case submit(String), speak, stopSpeaking
    case stop, continueTask, endTask, undo, tryAgain, keepWaiting, editRequest, guideInWriting
    /// Transient local app chooser callbacks matching `LiveSessionController.chooseApp(id:index:)`
    /// and `dismissAppChoice(id:)`. Never carries raw app labels.
    case chooseApp(id: UUID, index: Int), dismissAppChoice(id: UUID)
    case connectModel, chooseModel, openModelSettings, signIn, replaceKey, acceptCharges, useLocalModel, changeLimit
    case allowAccessibility, allowScreenRecording, continueWithoutPicture, usePicture
    case shareNamesOnce, shareNamesAlways, declineSharing
    case newTask, openHistory, openSettings, hidePip, openPip, closePanel, quit
}

/// Which parts of the panel a state shows.
extension TaskView {
    /// Pip is busy with this task. Stop is on screen in all of these.
    var isRunning: Bool {
        switch state {
        case .looking, .working, .asking: true
        case .idle, .ended: false
        }
    }

    var end: TaskEnd? {
        if case .ended(let end) = state { end } else { nil }
    }

    /// Steps as they may be shown. After the end nothing is still going on, so a
    /// step without a reported result is one that may have happened.
    var shownSteps: [TaskStepItem] {
        guard end != nil else { return steps }
        return steps.map { step in
            var step = step
            if step.mark == .working { step.mark = .unsure }
            return step
        }
    }

    func count(_ marks: StepMark...) -> Int { shownSteps.filter { marks.contains($0.mark) }.count }

    /// Something was sent to an app, so "nothing was changed" would be untrue.
    var hasActed: Bool { steps.contains { $0.mark != .skipped } }
}

extension PanelState {
    /// Pip's look always stands for a real state.
    func look(in mode: PipMode) -> MascotExpression {
        if isListening { return .listening }
        // Still working until the session confirms the stop.
        if stopPending, task.isRunning { return .thinking }
        if liveVoiceAsked, task.blocker == nil, !task.isRunning { return .blocked }
        if let blocker = task.blocker {
            switch blocker {
            case .noModel: return .noModel
            case .slow: return .thinking
            case .busy: return .working
            case .noWindow, .needsNamesAndText: return .waitingApproval
            case .modelRetired, .signedOut, .planUsedUp, .badKey, .chargesUnclear,
                 .offline, .localServerOff, .spendingLimit, .priceUnknown,
                 .noAccessibility, .permissionLost, .noScreenRecording,
                 .unreadableWindow, .windowTooBig, .passwordOnScreen,
                 .secretOnScreen, .secretInRequest, .humanCheck, .helperRestarted:
                return .blocked
            }
        }
        if ambiguousApp != nil, !task.isRunning { return .waitingApproval }
        switch task.state {
        case .idle: return model == nil ? .noModel : .idle
        case .looking: return .thinking
        case .asking: return .waitingApproval
        case .working:
            switch mode {
            case .act: return .working
            case .guide: return .guiding
            case .watch: return .watching
            }
        case .ended(let end):
            switch end {
            case .checked: return .done
            // Never the finished face for something nobody checked.
            case .sentNotChecked, .question, .paused: return .waitingApproval
            case .stopped, .takenOver: return .stopped
            case .partly, .mayHaveChanged, .notPossible, .needsWholeRequest: return .blocked
            }
        }
    }

    var modelPlace: ModelTag.Place {
        guard let model else { return .none }
        if let company = model.company { return .online(model: model.name, company: company) }
        return .thisMac(model: model.name)
    }
}

/// Focus target inside the local-only ambiguous app chooser. Starts as nil so
/// nothing is pre-selected or launched by default.
enum AmbiguousAppFocus: Hashable {
    case candidate(Int)
    case cancel

    static func move(from current: Self?, direction: MoveCommandDirection, candidateCount: Int,
                     canChoose: Bool = true) -> Self? {
        guard canChoose, candidateCount > 0 else {
            return direction == .up || direction == .down ? .cancel : current
        }
        switch direction {
        case .down:
            switch current {
            case nil: return .candidate(0)
            case .candidate(let index) where index + 1 < candidateCount: return .candidate(index + 1)
            case .candidate: return .cancel
            case .cancel: return .candidate(0)
            }
        case .up:
            switch current {
            case nil, .candidate(0): return .cancel
            case .candidate(let index): return .candidate(index - 1)
            case .cancel: return .candidate(candidateCount - 1)
            }
        default:
            return current
        }
    }
}

/// Single source of truth for what `CommandPanel`, `PanelComposer`, and `MenuBarPanel`
/// show and announce for a given `(PanelState, PipMode)`.
struct PanelPresentation: Equatable {
    let state: PanelState
    let mode: PipMode

    var task: TaskView { state.task }

    /// A finished task makes room for the next one. A paused or taken over task still holds the panel.
    var holdsPanel: Bool {
        switch task.end {
        case .paused, .takenOver: true
        default: task.isRunning
        }
    }

    /// Stop stays on screen for the whole time Pip is working, including while
    /// a stop is still waiting to be confirmed.
    var showsStop: Bool { task.isRunning }

    var activeAmbiguousApp: PanelAppChoice? { state.ambiguousApp }

    /// Choosing stays disabled until the original task finishes (matching session `chooseApp(id:index:)`).
    var canChooseAmbiguousApp: Bool { !task.isRunning && activeAmbiguousApp != nil }

    var blocker: PanelMessage? {
        let messageSource: PanelMessage?
        if let blocker = task.blocker {
            messageSource = PanelMessage(blocker: blocker, state: state)
        } else if state.liveVoiceAsked {
            messageSource = .liveVoiceGuide
        } else {
            messageSource = nil
        }
        guard var message = messageSource else { return nil }
        // One Stop is enough, and the header has it.
        if task.isRunning { message.choices.removeAll { $0.action == .stop } }
        if case .needsWholeRequest = task.end {
            message.choices.removeAll { $0.action == .continueTask }
        }
        return message
    }

    var outcome: PanelMessage? {
        guard let end = task.end else { return nil }
        // The card below says why. Doubt about a change is never left out.
        if case .notPossible = end, blocker != nil { return nil }
        var message = PanelMessage(end: end, task: task)
        // While any blocker is active (including secretInRequest and spendingLimit),
        // continuing belongs only to the blocker card when allowed at all.
        if blocker != nil {
            message.choices.removeAll { $0.action == .continueTask }
        }
        return message
    }

    var blockerHoldsPrimary: Bool { !(blocker?.choices ?? []).isEmpty }

    var hasMainButton: Bool {
        !(blocker?.choices ?? []).isEmpty || !(outcome?.choices ?? []).isEmpty || activeAmbiguousApp != nil
    }

    /// Guide and Watch have nothing to correct while they run.
    var showsComposer: Bool { !task.isRunning || (mode == .act && task.state != .asking) }

    var composerTakesFocus: Bool { !task.isRunning && activeAmbiguousApp == nil }

    /// False while an ambiguous app chooser is open, so Return never triggers a default launch or submit.
    var composerAllowsDefaultAction: Bool { activeAmbiguousApp == nil }

    private var isPaused: Bool { if case .paused = task.end { true } else { false } }

    var composerFieldLabel: String {
        if task.isRunning || isPaused { return "Change this task" }
        if case .question = task.end { return "Your answer" }
        return "Your request"
    }

    var composerSendLabel: String {
        if task.isRunning || isPaused { return "Change task" }
        if case .question = task.end { return "Answer" }
        return "Start"
    }

    var composerSpeakLabel: String? {
        guard state.canSpeak else { return nil }
        return state.isListening ? "Stop listening" : "Speak"
    }

    /// VoiceOver labels of all controls currently shown in `PipWithPanel`.
    var controlLabels: [String] {
        var names = ["Close Pip's panel", "Pip's panel"]
        if holdsPanel {
            if showsStop { names.append("Stop") }
        } else {
            names.append("Mode")
            names.append("Model")
        }
        if let outcome {
            names.append(contentsOf: outcome.choices.map(\.title))
            if task.canUndo { names.append("Undo") }
        }
        if let ambiguous = activeAmbiguousApp {
            names.append("Which one do you mean?")
            names.append(contentsOf: ambiguous.options.map(\.name))
            names.append("Cancel")
        }
        if let blocker {
            names.append(contentsOf: blocker.choices.map(\.title))
            if blocker.offersDirectCommands { names.append("What works without one") }
        }
        if showsComposer {
            names.append(composerFieldLabel)
            if let speak = composerSpeakLabel { names.append(speak) }
            names.append(composerSendLabel)
        }
        names.append("More")
        return names
    }
}
