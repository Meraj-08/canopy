import CanopyBrainClient
import Foundation

enum OnboardingStep: Int, CaseIterable, Codable, Sendable {
    case welcome = 1, model, permissions, firstTask

    var title: String {
        switch self {
        case .welcome: "Hi, I’m Canopy."
        case .model: "Which AI would you like to use?"
        case .permissions: "Choose what Canopy can access"
        case .firstTask: "Make it yours"
        }
    }
}

/// Where the introduction stands when macOS needs Canopy to reopen while the user
/// looks at it again. The first time through, `Preferences.step` holds the place.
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

extension OnboardingStore {
    @MainActor
    func placeAtLaunch(preferences: Preferences) -> OnboardingStep? {
        guard !preferences.unreadable else { return nil }
        if case .state(var state) = load() {
            // Import an older introduction only before any progress in Preferences.
            if preferences.value.revision == 1, preferences.value.step == .meet {
                let saved = state.ending == nil ? Preferences.Step(state.step) : .finished
                guard preferences.update({ $0.step = saved }) else { return nil }
            }
            if state.returnsOnce {
                state.didOpen()
                save(state)
                return state.step
            }
        }
        let saved = preferences.value
        if saved.step == .firstTask && saved.reviewedSetupAccess != true { return .permissions }
        return saved.step == .finished ? nil : OnboardingStep(saved.step)
    }
}

extension Preferences.Step {
    init(_ step: OnboardingStep) {
        self = switch step {
        case .welcome: .meet
        case .model: .model
        case .permissions: .permissions
        case .firstTask: .firstTask
        }
    }
}

extension OnboardingStep {
    init(_ saved: Preferences.Step) {
        self = switch saved {
        case .meet, .finished: .welcome
        case .model: .model
        case .permissions: .permissions
        case .firstTask: .firstTask
        }
    }
}

/// Avoid binding privacy grants and login items to a temporary application copy.
enum CanopyInstallLocation {
    static func requiresMove(_ bundleURL: URL, readOnly: (URL) -> Bool? = {
        try? $0.resourceValues(forKeys: [.volumeIsReadOnlyKey]).volumeIsReadOnly
    }) -> Bool {
        guard bundleURL.pathExtension.lowercased() == "app" else { return false }
        func temporary(_ location: URL) -> Bool {
            let path = location.path
            return location.pathComponents.contains("AppTranslocation")
                || location.deletingLastPathComponent().lastPathComponent == "Downloads"
                || path.hasPrefix("/tmp/") || path.hasPrefix("/private/tmp/")
                || path.hasPrefix(FileManager.default.temporaryDirectory.path + "/")
        }
        if temporary(bundleURL) { return true }
        let resolved = bundleURL.resolvingSymlinksInPath().standardizedFileURL
        if temporary(resolved) { return true }
        // Missing metadata is not evidence that a writable external installation is a DMG.
        return resolved.path.hasPrefix("/Volumes/") && readOnly(resolved) == true
    }
}
