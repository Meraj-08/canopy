import CanopyBrainClient
import Foundation

/// Saved companies and the connected model, from preferences and the provider list.
/// A live connection never fills a saved slot. An empty provider list means direct commands only.
/// The panel's Act, Guide, and Watch control, bound to the session's execution mode.
struct PanelModeChoice: Equatable {
    var returnMode: BrainExecutionMode
    var watching: Bool
    var active: BrainExecutionMode
    var watchOpen: Bool

    var selection: PipMode {
        if watching || watchOpen { return .watch }
        return active == .guide ? .guide : .act
    }

    /// The first segment names the mode a task would use. Preview is not labeled Act.
    var actTitle: String {
        switch active == .guide ? returnMode : active {
        case .dryRun: "Preview"
        case .drive: "Drive"
        case .guide, .background: "Act"
        }
    }

    /// The execution mode to select, if the segment changes one. Watch does not.
    func executionMode(for next: PipMode) -> BrainExecutionMode? {
        switch next {
        case .watch: return nil
        case .guide: return .guide
        case .act: return returnMode == .guide ? .background : returnMode
        }
    }
}

/// Keeps the open-draft review in front of every start and retry.
enum PanelDraftGate {
    @discardableResult
    @MainActor
    static func submit(_ text: String, draft: GoalDraft, isPrivate: Bool,
                       resolve: @escaping @Sendable (String) async -> String? = OpenGoalReview.resolve,
                       keepAfterRefusal: () -> Bool = { true },
                       send: () -> Bool) -> Bool {
        let typed = text
        draft.text = typed
        guard draft.readyToSubmit(isPrivate: isPrivate, resolve: resolve) else { return false }
        if !send() {
            // A discarded voice suggestion must stay cleared. An ordinary refusal keeps the typed text.
            if keepAfterRefusal() { draft.text = typed }
            return false
        }
        return true
    }
}

/// The execution modes the workspace already offers, with the labels the panel shows.
enum PanelExecutionChoices {
    static let modes: [BrainExecutionMode] = [.dryRun, .guide, .background, .drive]

    static func title(_ mode: BrainExecutionMode) -> String {
        switch mode {
        case .dryRun: "Preview"
        case .guide: "Guide"
        case .background: "Background"
        case .drive: "Drive"
        }
    }
}

enum PanelNotesLine {
    /// Shown for the whole active task, including the running layout.
    static func sentence(_ appName: String?) -> String? {
        guard let name = appName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return "Using your notes for \(name)"
    }

    /// Shown beside the app-name line. Empty text stays hidden.
    static func notice(_ text: String?) -> String? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }
}

enum PanelSessionFacts {
    static func place(providerSpec: String?) -> SavedPlace {
        guard let spec = providerSpec?.trimmingCharacters(in: .whitespacesAndNewlines), !spec.isEmpty else {
            return .none
        }
        guard let selection = PlannerModelSelection(providerSpec: spec) else { return .unknown }
        if Preferences.PlannerRoutes.local(spec) || selection.routeID == "local" {
            return .onThisMac
        }
        switch ModelAccountCheck.canonicalRoute(selection.routeID) {
        case "openai", "codex-app-server":
            return .company("OpenAI")
        case "anthropic":
            return .company("Anthropic")
        case "gemini", "antigravity-acp":
            return .company("Google")
        case "openrouter":
            return .company("OpenRouter")
        case "grok-acp":
            return .company("xAI")
        case "fake":
            return .none
        default:
            return .unknown
        }
    }

    /// While tasks are kept on this Mac, a known online company is not who receives them.
    /// An unknown or blank saved slot stays unknown.
    /// The company named before a task is sent. A saved model wins. Otherwise the
    /// first saved provider chain entry is the route, matching the old menu bar.
    static func savedRoute(preferred: String?, providerChain: String) -> String? {
        savedSpecs(preferred: preferred, fallback: nil, providerChain: providerChain).first
    }

    /// Every saved company a task may reach. A preferred model is the main route
    /// and the fallback setting is its backup. With no preferred model, each
    /// enabled provider in the saved chain is named.
    static func savedSpecs(preferred: String?, fallback: String?, providerChain: String) -> [String] {
        func clean(_ raw: String?) -> String {
            raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        var specs: [String] = []
        func add(_ raw: String?) {
            let text = clean(raw)
            guard !text.isEmpty, !specs.contains(text) else { return }
            specs.append(text)
        }
        let preferred = clean(preferred)
        if !preferred.isEmpty {
            add(preferred)
            add(fallback)
        } else {
            for part in providerChain.split(separator: ",") { add(String(part)) }
            add(fallback)
        }
        return specs
    }

    static func recipients(main: String?, backup: String?, localOnly: Bool) -> SavedRecipients {
        recipients(specs: [main, backup].compactMap { $0 }, localOnly: localOnly)
    }

    static func recipients(specs: [String], localOnly: Bool) -> SavedRecipients {
        var places = specs.map { place(providerSpec: $0) }
        if localOnly {
            places = places.map { place in
                if case .company = place { return .onThisMac }
                return place
            }
        }
        return SavedRecipients(places: places)
    }

    /// The confirmed active model, or the connected route when nothing is selected.
    /// Saved preferences stay on the recipient line. Nil means direct commands only.
    static func model(connectedProviders: [String], active: String?, connectedRoute: String?, localOnly: Bool) -> ModelRow? {
        guard !connectedProviders.isEmpty else { return nil }
        let spec = [active, connectedRoute].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        guard let spec, let selection = PlannerModelSelection(providerSpec: spec) else { return nil }
        let place = recipients(main: spec, backup: nil, localOnly: localOnly).main
        let company: String?
        if case .company(let name) = place { company = name } else { company = nil }
        return ModelRow(id: selection.providerSpec, name: selection.modelID, company: company, state: .working)
    }

    static func localModel(connectedProviders: [String], current: ModelRow?) -> ModelRow? {
        for spec in connectedProviders {
            guard case .onThisMac = place(providerSpec: spec),
                  let selection = PlannerModelSelection(providerSpec: spec) else { continue }
            if selection.providerSpec == current?.id { continue }
            return ModelRow(id: selection.providerSpec, name: selection.modelID, company: nil, state: .found,
                            recommended: "On this Mac")
        }
        return nil
    }

    /// The session's task, plus a working state when the session is running and has not reported one.
    static func task(_ view: TaskView, sessionRunning: Bool) -> TaskView {
        var view = view
        if sessionRunning, view.state == .idle { view.state = .working }
        return view
    }
}
