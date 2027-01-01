import CanopyBrainClient
import Foundation

/// Everything the introduction shows. The live session fills it in.
struct OnboardingScreen: Equatable {
    var step: OnboardingStep = .welcome
    var models = OnboardingModels()
    var permissions = OnboardingPermissions()
    var task = OnboardingTask()
    /// The shortcut actually registered by the session, including any fallback.
    var registeredShortcut: AssistantShortcut?
    var preferredShortcut: AssistantShortcut = .controlSpace
    var shortcutStatus = ""
    var listenOnOpen = false
    var whisperReady = false
    var replay = false
    enum SavedModelState: Equatable { case checking, ready, unavailable }
    var savedModelState: SavedModelState = .ready
    var savedModelName: String?

    var showsActivation: Bool { step == .firstTask && task.phase == .choosing }
    var canChangeLaunchListening: Bool { !replay && (listenOnOpen || (permissions.microphone.isAllowed && whisperReady)) }
    var listeningDetail: String {
        if !permissions.microphone.isAllowed { return "Allow Microphone in Permissions to speak. You can keep typing." }
        if !whisperReady { return "Apple Speech creates drafts for review. Set up a verified live model in Voice or keep typing." }
        return listenOnOpen ? "Start Canopy will try to listen when a supported window is ready." : "Start with the microphone off and type instead."
    }
}

/// One way to connect a model: the shared row, plus the facts the connection
/// service gives with it.
struct OnboardingChoice: Identifiable, Equatable {
    enum Kind: Equatable { case plan, local, key }

    var row: ModelRow
    var kind: Kind
    /// The model's friendly name, once it is known.
    var model: String?
    /// The service's line about possible extra charges, when the user must agree to it.
    var charge: String?
    /// Replaces the usual second line, for example why it can't be used.
    var note: String?
    /// Set while this plan's own sign-in or account check runs.
    var stage: SignInStage?
    /// Why the last sign-in did not finish.
    var signInProblem: String?
    /// The company confirmed the account. This alone never means the plan can be used.
    var signedIn = false

    var id: String { row.id }
    var modelName: String { model ?? row.name }
    var displayName: String {
        guard let model, model != row.name else { return row.name }
        return "\(row.name) · \(model)"
    }
    var company: String { row.company ?? "this Mac" }

    var detail: String {
        // Beside a waiting sign-in, this says why its page can't be opened again yet.
        if let signInProblem { return signInProblem }
        if let stage { return stage.words(company) }
        if let note { return note }
        switch (kind, row.company) {
        case (.plan, _):
            return row.state == .signedIn ? "Uses your plan. Press Use to check that it answers." : "Uses the plan you already pay for"
        case (.local, _): return "Stays on this Mac. Free."
        case (.key, let company?):
            switch row.state {
            case .keySaved, .checking, .working: return "Pay per use with your \(company) API key"
            default: return "Needs an API key from \(company)"
            }
        case (.key, nil): return "OpenAI, Anthropic or Google. You pay them per use."
        }
    }
}

struct OnboardingModels: Equatable {
    enum Search: Equatable {
        case looking, nothingFound, couldNotLook
        /// In the order the service gave.
        case found([OnboardingChoice])
    }

    var search: Search = .looking
    /// The online model waiting for the user's agreement.
    var asking: String?
    /// The model whose check just failed. Its row holds the reason.
    var failed: String?
    /// The user's own Claude Code and Grok Build. Never counts toward Continue.
    var clients: [ClientApp: ClientState] = [:]

    /// The visible list and VoiceOver must describe the same options.
    var visibleSearch: Search {
        guard case .found(let rows) = search else { return search }
        let visible = rows.compactMap { choice -> OnboardingChoice? in
            // Grok is offered with an API key instead. See KeyConnection.
            if choice.id == ModelAccountCheck.grok.rawValue { return nil }
            guard choice.row.company == "Anthropic" || choice.id == "claude-code" || choice.id == "anthropic-api"
            else { return choice }
            // Claude subscriptions are unavailable. Never advertise the key as a ready plan.
            guard choice.kind == .key else { return nil }
            var key = choice
            key.row.recommended = nil
            switch key.row.state {
            case .signedIn, .signedOut: key.row.state = .found
            default: break
            }
            return key
        }
        return visible.isEmpty ? .nothingFound : .found(visible)
    }

    var choices: [OnboardingChoice] {
        if case .found(let rows) = visibleSearch { return rows }
        return []
    }

    var askingChoice: OnboardingChoice? { choices.first { $0.id == asking } }
    /// The one model being asked for a reply. Signing in to a plan never blocks the other rows.
    var checking: OnboardingChoice? { choices.first { $0.row.state == .checking && $0.stage == nil } }
    func hasKey(_ company: String) -> Bool { choices.contains { $0.kind == .key && $0.row.company == company && $0.row.state != .found } }
    var working: OnboardingChoice? { choices.first { $0.row.state == .working } }

    var canContinue: Bool { working != nil && checking == nil && asking == nil && failed == nil }

    var problem: OnboardingProblem? {
        guard let choice = choices.first(where: { $0.id == failed }), case .blocked(let blocker) = choice.row.state else { return nil }
        return OnboardingProblem(blocker, with: choice)
    }

    /// The companies that **Sign in** would ask.
    var companiesToAsk: [String] {
        choices.filter { $0.kind == .plan && $0.row.state == .found }.compactMap(\.row.company)
    }
}

enum OnboardingPermission: Equatable {
    case missing
    /// macOS was asked. The user finishes it in System Settings.
    case waiting
    case allowed
    /// Accessibility since macOS 27.3: allowed, but not for every app.
    case chosenAppsOnly
    /// macOS keeps saying no until Canopy is opened again.
    case needsReopen
    /// macOS still lists the copy from before an update.
    case olderCopy, denied, revoked

    var isAllowed: Bool { self == .allowed || self == .chosenAppsOnly }
}

struct OnboardingPermissions: Equatable {
    var accessibility: OnboardingPermission = .missing
    var screenRecording: OnboardingPermission = .missing
    var microphone: OnboardingPermission = .missing

    var all: [(CanopyPermission, OnboardingPermission)] {
        [(.screenRecording, screenRecording), (.accessibility, accessibility), (.microphone, microphone)]
    }
}

struct OnboardingTask: Equatable {
    enum Phase: Equatable {
        case choosing
        /// Before the first Act task ever: may Pip use the pointer and keyboard?
        case askingPointer
        /// The user keeps the pointer to themselves and this task cannot run without it. Nothing started.
        case needsPointer
        /// macOS refused to tell Canopy about the user's own input.
        case inputMonitoring(OnboardingPermission)
        /// Running in the command panel, or ended there.
        case task(TaskView)
    }

    // Requesting a stop is not a result. Wait for the session to confirm it.
    var isRunning: Bool {
        guard case .task(let view) = phase, view.blocker == nil else { return false }
        if case .ended = view.state { return false }
        return true
    }

    var phase: Phase = .choosing
    var hasAccessibility = true
    var hasModel = true
}

/// Only a complete request can leave the view.
struct OnboardingDraft {
    var text: String
    var mode: PipMode

    init(_ request: OnboardingRequest? = nil) {
        text = request?.text ?? ""
        mode = request?.mode ?? .act
    }

    func request(hasModel: Bool) -> OnboardingRequest? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return .init(text: trimmed, mode: hasModel ? mode : .act)
    }
}

struct OnboardingRequest: Equatable {
    var text: String
    var mode: PipMode

    /// Needs no internet, no model, and touches nothing the user already has.
    static let act = Self(text: "Open TextEdit, create a new blank document, and type Hello from Canopy", mode: .act)
    /// A new TextEdit document is made with the pointer and keyboard.
    @MainActor var needsPointer: Bool {
        LiveSessionController.isNewTextEditSubmission(text)
    }
    static let guide = Self(text: "Show me how to make a new folder in Finder", mode: .guide)
}

/// Everything the user can do here. Nothing is decided by the screen itself.
enum OnboardingAction: Equatable {
    case next, back, skipSetup, finish, openVoice, fixModel
    case activate, selectShortcut(AssistantShortcut), listenOnOpen(Bool)
    // Model
    case lookAgain, getOllama
    case client(ClientApp, ClientAction)
    case signIn(String), cancelSignIn(String), openSignInPage(String), useSignInCode(String), howToGet(String), howToStart(String)
    /// Nil adds a key without picking a company first.
    case addKey(String?)
    /// Opens the agreement for an online model. A local model starts its check.
    case choose(String)
    /// The only action that counts as agreeing to an online model.
    case use(String, sendNamesAndText: Bool)
    case cancelUse
    case showProblem(String), tryAgain(String), keepWaiting(String), stopCheck(String), chooseAnother
    // Permissions
    case recheckAccess
    case allow(CanopyPermission), openSystemSettings(CanopyPermission), reopenCanopy
    // First task
    case start(OnboardingRequest), allowPointer, declinePointer, openSettings, stopTask, tryAnotherTask, fixAccessibility
}
