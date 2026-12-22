import Foundation

enum OnboardingStep: Int, CaseIterable, Codable, Sendable {
    case welcome = 1, model, permissions, firstTask

    var title: String {
        switch self {
        case .welcome: "Hi, I’m Pip."
        case .model: "Choose who does the thinking"
        case .permissions: "Let Pip see and use your apps"
        case .firstTask: "Try something real"
        }
    }
}

/// Where the introduction stands. It is shown once: finishing and skipping are
/// both final, and only the user can ask for it again.
struct OnboardingState: Equatable, Codable, Sendable {
    enum Ending: String, Codable, Sendable { case finished, skipped }

    private(set) var step: OnboardingStep = .welcome
    private(set) var ending: Ending?
    /// The user pressed Reopen Canopy, so the next launch comes back here, once.
    private(set) var returnsOnce = false

    init() {}

    var opensAtLaunch: Bool { ending == nil || returnsOnce }

    mutating func next() { step = OnboardingStep(rawValue: step.rawValue + 1) ?? step }
    mutating func back() { step = OnboardingStep(rawValue: step.rawValue - 1) ?? step }
    mutating func go(to step: OnboardingStep) { self.step = step }

    mutating func finish() { end(.finished) }
    mutating func skip() { end(.skipped) }

    /// Settings > General > Show the introduction again. It stays ended, so
    /// closing it half way does not bring it back at the next launch.
    mutating func showAgain() {
        step = .welcome
        returnsOnce = false
    }

    /// macOS needs a restart of the app before a permission counts.
    mutating func willReopen() { returnsOnce = true }
    mutating func didOpen() { returnsOnce = false }

    private mutating func end(_ how: Ending) {
        ending = ending ?? how
        returnsOnce = false
    }
}

extension OnboardingState {
    /// What an earlier version of Canopy left on this Mac.
    struct Earlier: Equatable, Sendable {
        var completed = false
        /// The page of a setup that was open when the app quit.
        var openPage: String?
        var usedBefore = false
    }

    /// Reads only the place. It never carries a permission, sharing or pointer
    /// choice over. Finished wins over an old draft.
    init(earlier: Earlier) {
        self.init()
        if earlier.completed {
            finish()
        } else if let page = earlier.openPage {
            switch page {
            case "agent", "share": step = .model
            case "permissions": step = .permissions
            case "voice", "practice": step = .firstTask
            default: break
            }
        } else if earlier.usedBefore {
            finish()
        }
    }
}

/// Keeps the state in the settings store it is given. There is no default, so a
/// test can never reach the user's own settings by accident.
struct OnboardingStore {
    static let key = "canopy.onboarding.v1"

    enum Saved: Equatable { case nothing, state(OnboardingState), unreadable }

    private struct Record: Codable {
        var version = 1
        var state: OnboardingState
    }

    let defaults: UserDefaults

    func load() -> Saved {
        guard let object = defaults.object(forKey: Self.key) else { return .nothing }
        guard let data = object as? Data, let record = try? JSONDecoder().decode(Record.self, from: data),
              record.version == 1 else { return .unreadable }
        return .state(record.state)
    }

    /// Unreadable or newer settings are left as they are. True when the state
    /// was saved and read back.
    @discardableResult
    func save(_ state: OnboardingState) -> Bool {
        guard load() != .unreadable, let data = try? JSONEncoder().encode(Record(state: state)) else { return false }
        defaults.set(data, forKey: Self.key)
        return load() == .state(state)
    }
}
