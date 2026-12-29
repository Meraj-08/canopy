import CanopyBrainClient
import CanopyCore
import CanopySpeech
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
    /// Saved main model and saved backup. Never filled from the live connection.
    /// Nil means the host has not said, which is treated as unknown.
    var savedRecipients: SavedRecipients?
    var plannerCompanies: [String] = []
    var checkerCompany: String?
    /// Whether the request reached a model. Steps do not decide this.
    var requestSent: RequestDelivery = .unknown
    /// The host can pause and then apply a correction. Off, so a running task
    /// has no field that would call `submitDraft`.
    var canCorrect = false
    /// A live view can answer questions while the task runs.
    var canAsk = false
    /// The question card needs the wider picture layout.
    var approvalNeedsPicture = false
    /// Private tasks exist only when the host says so.
    var supportsPrivateTasks = false
    /// This task is private, so it is not written to History.
    var isPrivate = false
    /// Transient local-only app choices from the session. Never persisted.
    var ambiguousApp: PanelAppChoice?
    /// False hides the microphone.
    var canSpeak = false
    var dictation: VoiceControlActivity = .idle
    var hasPendingTranscript = false
    var ownsDictation = false
    var liveCapture = false
    var isListening: Bool { dictation == .listening || liveCapture }
    /// The user asked to stop. The task stays in its running state until the
    /// session reports that it stopped. A pending stop is not "Stopped".
    var stopPending = false
    /// The user asked for live voice guiding, which is off. Not a session blocker:
    /// the screen shows the section 3.9 message from this flag alone.
    var liveVoiceAsked = false

    var recipientLine: RecipientLine {
        savedRecipients?.line(planners: plannerCompanies, checker: checkerCompany)
            ?? RecipientLine(who: nil, warning: RecipientLine.unknownWarning, mayGrant: false,
                             spoken: "Canopy can't tell which company a task may go to.")
    }

    /// Width of the question card. 480 with a picture, otherwise 440.
    var approvalWidth: CGFloat {
        approvalNeedsPicture ? Theme.Size.approvalWidthWithPicture : Theme.Size.approvalWidth
    }
}

/// Where a saved model sends a task. Same cases as settings: on this Mac, a
/// company, or unknown. `none` means that slot was not saved. `blank` is a
/// company name that is empty.
enum SavedPlace: Equatable {
    case none
    case onThisMac
    case company(String)
    case unknown
    case blank
}

/// The saved main model and its saved backup. Not the model that is connected now.
struct SavedRecipients: Equatable {
    var main: SavedPlace = .none
    var backup: SavedPlace = .none
    /// Companies after the backup. Empty for a one- or two-slot save.
    var further: [SavedPlace] = []

    init(main: SavedPlace = .none, backup: SavedPlace = .none, further: [SavedPlace] = []) {
        self.main = main
        self.backup = backup
        self.further = further
    }

    init(places: [SavedPlace]) {
        main = places.first ?? .none
        backup = places.count > 1 ? places[1] : .none
        further = Array(places.dropFirst(2))
    }

    var line: RecipientLine { RecipientLine.make(main: main, backup: backup, further: further) }

    /// Additional destinations never replace a saved slot or authorize a grant.
    func line(planners: [String], checker: String?) -> RecipientLine {
        var places = further
        for name in planners where !([main, backup] + places).contains(.company(name)) {
            places.append(.company(name))
        }
        var result = RecipientLine.make(main: main, backup: backup, further: places)
        result.mayGrant = result.mayGrant && line.mayGrant
        guard let checker, !([main, backup] + places).contains(.company(checker)) else { return result }
        // A checker can receive text alongside the planner, even if the planner is local.
        let check = "\(checker) may check steps using text on screen."
        if let spoken = result.spoken, result.who != nil || result.warning != nil {
            result.spoken = spoken + " " + check
        } else {
            result.spoken = check
        }
        result.who = [result.who, checker].compactMap { $0 }.joined(separator: " and ")
        return result
    }
}

/// What the panel may say about who receives a task, and whether sharing may be granted.
struct RecipientLine: Equatable {
    /// Known companies and "On this Mac", joined. Kept even when a grant is withheld.
    var who: String?
    /// Set when a saved slot is unknown or blank. Grants stay off.
    var warning: String?
    var mayGrant: Bool
    /// Disclosure shown in the footer, the names prompt and a running correction.
    var spoken: String?

    var text: String? { spoken }

    static let unknownWarning = "Canopy doesn't know every company that may receive a task."

    static func make(main: SavedPlace, backup: SavedPlace, further: [SavedPlace] = []) -> RecipientLine {
        let places = [main, backup] + further
        let mainLocal = isLocal(main)
        let backupLocal = isLocal(backup)
        let mainMissing = isUnknown(main)
        let backupMissing = isUnknown(backup) || further.contains(where: isUnknown)
        let who = PanelCopy.companyList(places.compactMap(company))
        let named = who.isEmpty ? nil : who
        if mainMissing || backupMissing {
            return RecipientLine(who: named, warning: unknownWarning, mayGrant: false,
                                 spoken: speak(named: named, mainLocal: mainLocal, backupLocal: backupLocal,
                                               mainMissing: mainMissing, backupMissing: backupMissing))
        }
        if mainLocal || backupLocal, named == nil {
            return RecipientLine(who: nil, warning: nil, mayGrant: true, spoken: "Tasks stay on this Mac.")
        }
        guard let named else { return RecipientLine(who: nil, warning: nil, mayGrant: false, spoken: nil) }
        // A local slot is not named. One company is named once.
        return RecipientLine(who: named, warning: nil, mayGrant: true, spoken: "A task may go to \(named).")
    }

    private static func company(_ place: SavedPlace) -> String? {
        guard case .company(let name) = place else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isLocal(_ place: SavedPlace) -> Bool {
        if case .onThisMac = place { return true }
        return false
    }

    private static func isUnknown(_ place: SavedPlace) -> Bool {
        switch place {
        case .unknown, .blank: true
        case .company(let name): name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .none, .onThisMac: false
        }
    }

    /// One sentence for the footer, the names prompt and a running correction.
    private static func speak(named: String?, mainLocal: Bool, backupLocal: Bool,
                              mainMissing: Bool, backupMissing: Bool) -> String {
        if backupMissing, !mainMissing {
            if let named, !mainLocal {
                return "A task may go to \(named), and to a backup model whose company Canopy can't tell."
            }
            if mainLocal {
                if let named {
                    return "A task may stay on this Mac, or go to \(named). Canopy can't tell every company."
                }
                return "A task may stay on this Mac, or go to a backup model whose company Canopy can't tell."
            }
            return "A task may go to a backup model whose company Canopy can't tell."
        }
        if mainMissing, !backupMissing {
            if let named, backupLocal {
                return "A task may stay on this Mac, or go to \(named). Canopy can't tell every company."
            }
            if let named {
                return "A task may go to a model whose company Canopy can't tell, and to \(named)."
            }
            if backupLocal {
                return "A task may go to a model whose company Canopy can't tell, or stay on this Mac."
            }
            return "A task may go to a model whose company Canopy can't tell."
        }
        if let named {
            return "A task may go to \(named). Canopy can't tell every company."
        }
        return "Canopy can't tell which company a task may go to."
    }
}

enum RequestDelivery: Equatable {
    case no, yes, unknown
}

/// What the user asked for. The owner handles every case, so no control can
/// do nothing. A request, a correction and an answer are all `submit`.
///
/// This screen does not call the session or write `UserDefaults`. The host
/// uses the one `LiveSessionController` on `CanopyAppDelegate.liveSession` and
/// its shared `preferences`. It reads `taskView` (and the same facts on
/// `taskState` and `blocker`), `hasPlannerModel`, `plannerLocalOnly`,
/// `needsOnlineConfirmation` and `connectedProviders`. An empty provider list
/// is direct commands only (`model == nil`). The host sets `savedRecipients`
/// from the saved primary and the saved backups together. Nil means unknown,
/// and sharing grants stay hidden. Saved choices go through
/// `preferences.update` only. `startFresh()` is only for explicit recovery.
/// Model changes use `selectPlannerModel(_:allowProviderManagedBilling:)` and
/// `plannerPrivacyChanged()`. A request uses `submitDraft()`. A stop sets
/// `stopPending` and stays on the running screen until `taskView` reports it.
enum PanelAction: Equatable {
    case fillCommand(String), submit(String), speak, stopSpeaking
    /// Pause the running task, then apply this correction. Not `submitDraft`.
    case correct(String)
    case stop, continueTask, endTask, undo, tryAgain, keepWaiting, editRequest, guideInWriting
    /// Which saved candidate the user picked, by the choice id and its index.
    /// The session on main has no method for this yet, so the host must keep the choice.
    case chooseApp(id: UUID, index: Int), dismissAppChoice(id: UUID)
    case connectModel, chooseModel, openModelSettings, signIn, replaceKey, acceptCharges, useLocalModel, changeLimit
    case allowAccessibility, allowScreenRecording, continueWithoutPicture, usePicture
    case shareNamesOnce, shareNamesAlways, declineSharing
    case allowPointer, declinePointer, allowInputMonitoring
    case newTask, newPrivateTask, openHistory, openSettings, hidePip, openPip, closePanel, quit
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
            case .noWindow, .needsNamesAndText, .needsPointer: return .waitingApproval
            case .modelRetired, .signedOut, .planUsedUp, .badKey, .chargesUnclear,
                 .offline, .localServerOff, .spendingLimit, .priceUnknown,
                 .noAccessibility, .permissionLost, .noScreenRecording, .noInputMonitoring,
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
            case .reply: return .idle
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

    /// A password, a human check, a secret on screen, or a signed-out model.
    /// The task field stays out of the panel until Continue or End task clears it,
    /// so a password cannot land in Pip's field and be sent as a task.
    var composerWithheld: Bool {
        switch task.blocker {
        case .passwordOnScreen, .humanCheck, .secretOnScreen, .signedOut: true
        default: false
        }
    }

    /// A running task shows the field only when the host can pause and correct.
    /// The default is off, so there is no field that would call `submitDraft`.
    var showsComposer: Bool {
        // Watch has its own start. The ordinary field would submit the previous execution mode.
        if mode == .watch { return false }
        if composerWithheld { return false }
        if task.isRunning { return state.canCorrect && mode == .act && task.state != .asking }
        return true
    }

    var composerCorrects: Bool { (task.isRunning || isPaused) && state.canCorrect }

    /// Opening the panel in a withheld state must not focus the field.
    var composerTakesFocus: Bool { showsComposer && activeAmbiguousApp == nil }

    /// False while an ambiguous app chooser is open, or the field is withheld,
    /// so Return never submits what the user is about to type elsewhere.
    var composerAllowsDefaultAction: Bool { showsComposer && activeAmbiguousApp == nil && composerCanSend }

    var composerCanSend: Bool { !composerStopsDictation && !state.hasPendingTranscript }

    private var isPaused: Bool { if case .paused = task.end { true } else { false } }

    var composerFieldLabel: String {
        if task.isRunning, state.canAsk { return "Change this task or ask about it" }
        if task.isRunning || isPaused { return "Change this task" }
        if case .question = task.end { return "Your answer" }
        return "Your request"
    }

    var composerSendLabel: String {
        if task.isRunning, state.canAsk { return "Send" }
        if task.isRunning || isPaused { return "Change task" }
        if case .question = task.end { return "Answer" }
        return "Start"
    }

    var composerStopsDictation: Bool {
        switch state.dictation {
        case .preparing, .listening, .transcribing: true
        default: false
        }
    }

    var composerSpeakLabel: String? {
        guard state.canSpeak else { return nil }
        switch state.dictation {
        case .preparing: return "Cancel microphone setup"
        case .listening: return state.ownsDictation ? "Finish dictation and review" : "Cancel dictation"
        case .transcribing: return "Cancel transcription"
        default: return "Dictate a draft to review before sending"
        }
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
