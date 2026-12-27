import Foundation

// What the screens show, agreed between the packages in the product spec
// (section 7.0). The live session fills these in. They hold only facts that
// were really reported, never raw error text.

public enum PipMode: CaseIterable, Sendable { case act, guide, watch }

public enum StepMark: CaseIterable, Sendable {
    /// Happening now.
    case working
    /// Done, and read back.
    case checked
    /// Sent, but not read back.
    case sent
    /// May have happened.
    case unsure
    case skipped, failed
}

/// One step as the user sees it. `TaskStep` is the brain's message, not this.
public struct TaskStepItem: Identifiable, Equatable, Sendable {
    public let id: Int
    public var text: String
    public var mark: StepMark

    public init(id: Int, text: String, mark: StepMark) {
        self.id = id
        self.text = text
        self.mark = mark
    }
}

/// How a task ended. Section 3.3.
public enum TaskEnd: Equatable, Sendable {
    case reply(String)
    case checked(String), sentNotChecked, partly, mayHaveChanged, notPossible(String)
    case question(String), stopped, takenOver, paused(until: Date)
    /// A correction could not be applied, so the paused task has ended. The panel
    /// says what was left, keeps the typed text and offers no Continue.
    case needsWholeRequest(pending: String)
}

public enum TaskState: Equatable, Sendable { case idle, looking, working, asking, ended(TaskEnd) }

/// Why Pip cannot start or go on. Section 3.9.
/// Said wherever a step cannot run because the user keeps the pointer to themselves.
public let pointerNeededMessage = "Pip needs your pointer and keyboard for this. You can allow them in Canopy Settings > Safety."

public enum Blocker: Equatable, Sendable {
    case noModel, signedOut, planUsedUp(resets: Date?), badKey, chargesUnclear(canAccept: Bool)
    /// The company no longer offers this model. Carries its friendly name.
    case modelRetired(String)
    /// An API key whose model has no known price. Never used for plans.
    case priceUnknown
    case offline, slow, localServerOff, spendingLimit(Decimal), noAccessibility, permissionLost
    case noScreenRecording, needsNamesAndText, noWindow, unreadableWindow, windowTooBig
    /// Act needs the user's own yes before Pip first uses the pointer and keyboard.
    case needsPointer
    /// macOS does not let Pip notice the user's own mouse and keys, so Act may not start.
    case noInputMonitoring
    case passwordOnScreen
    /// A code or secret was found. Nothing from that window went to the online company.
    case secretOnScreen
    /// The user's own request seems to hold a password, code or card number, so
    /// Canopy stopped. Keep the text in the field and out of History.
    case secretInRequest
    case humanCheck, helperRestarted(changed: Bool?), busy
}

public struct TaskView: Equatable, Sendable {
    public var request: String
    /// A resolved follow-up is display-only after its one reviewed submission.
    package var requiresFollowUpReview = false
    public var app: String?
    public var started: Date?
    public var steps: [TaskStepItem]
    public var state: TaskState
    public var blocker: Blocker?
    public var canUndo: Bool
    public var usedModel: Bool
    /// One line about what Pip is waiting for while a task runs.
    public var notice: String?
    /// What the user asked during this task. Display only, and never saved.
    public var liveAnswer: LiveAnswer?

    public init(request: String = "", app: String? = nil, started: Date? = nil, steps: [TaskStepItem] = [],
                state: TaskState = .idle, blocker: Blocker? = nil, canUndo: Bool = false, usedModel: Bool = false) {
        self.request = request
        self.app = app
        self.started = started
        self.steps = steps
        self.state = state
        self.blocker = blocker
        self.canUndo = canUndo
        self.usedModel = usedModel
    }
}

/// Where a model connection stands. Section 3.1, step 2.
public enum ModelState: Equatable, Sendable {
    case found, signedIn, signedOut, notInstalled, notRunning, keySaved, checking, working, blocked(Blocker), unsupported
}

public struct ModelRow: Identifiable, Equatable, Sendable {
    public let id: String
    public var name: String
    /// Who receives the data. Nil means the model runs on this Mac.
    public var company: String?
    public var state: ModelState
    /// The reason, in words. Nil when it is not the recommended one.
    public var recommended: String?

    public init(id: String, name: String, company: String? = nil, state: ModelState, recommended: String? = nil) {
        self.id = id
        self.name = name
        self.company = company
        self.state = state
        self.recommended = recommended
    }
}
