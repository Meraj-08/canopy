import Combine
import Foundation

/// Preferences for how Canopy opens and whether finished tasks are kept.
@MainActor
final class AppChoices: ObservableObject {
    static let showPipKey = "canopy.showPip"
    static let saveHistoryKey = "canopy.saveHistory"
    static let listenOnOpenKey = "canopy.listenOnOpen"

    @Published private(set) var showPip: Bool
    @Published private(set) var saveHistory: Bool
    @Published private(set) var listenOnOpen: Bool
    private let defaults: UserDefaults
    private let conversations: ConversationStore
    private var privacy: AnyCancellable?

    init(defaults: UserDefaults, conversations: ConversationStore) {
        self.defaults = defaults
        self.conversations = conversations
        showPip = defaults.object(forKey: Self.showPipKey) as? Bool ?? true
        saveHistory = defaults.object(forKey: Self.saveHistoryKey) as? Bool ?? true
        listenOnOpen = defaults.bool(forKey: Self.listenOnOpenKey)
        if !saveHistory { conversations.setPrivate(true) }
        // Leaving a private task must not quietly start saving again.
        privacy = conversations.$isPrivate.dropFirst().sink { [weak self] isPrivate in
            guard !isPrivate else { return }
            Task { @MainActor in
                guard let self, !self.saveHistory else { return }
                self.conversations.setPrivate(true)
            }
        }
    }

    func setShowPip(_ on: Bool) {
        defaults.set(on, forKey: Self.showPipKey)
        showPip = on
    }

    func setListenOnOpen(_ on: Bool) {
        defaults.set(on, forKey: Self.listenOnOpenKey)
        listenOnOpen = on
    }

    /// False while a task is running, because the running task already has its place.
    func setSaveHistory(_ on: Bool) -> Bool {
        guard on != saveHistory else { return true }
        guard conversations.canChangeSelection() else { return false }
        defaults.set(on, forKey: Self.saveHistoryKey)
        saveHistory = on
        conversations.setPrivate(!on)
        return conversations.isPrivate == !on
    }
}
