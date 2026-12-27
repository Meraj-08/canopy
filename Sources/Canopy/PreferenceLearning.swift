import CanopyBrainClient
import Combine
import Foundation

/// Volatile, opt-in evidence for this chat. Only the editor can nominate a
/// choice. A native read-back and a completed history entry must corroborate it.
@MainActor
final class PreferenceLearning: ObservableObject {
    private enum Position: String, CaseIterable {
        case left, right, center

        var note: String {
            switch self {
            case .left: "I prefer this app’s window on the left half of the screen."
            case .right: "I prefer this app’s window on the right half of the screen."
            case .center: "I prefer this app’s window centered on the screen."
            }
        }
    }

    private struct Choice: Equatable {
        let bundle: String
        let name: String
        let position: Position

        init?(_ entry: ConversationEntry) {
            guard entry.mode == BrainExecutionMode.drive.rawValue, let bundle = entry.target,
                  CapturePrivacyFilter().allowsWindow(bundleID: bundle) else { return nil }
            // Use fixed names for both recognition and display. Never use a
            // window title, localized application label or action argument.
            let name: String
            switch bundle {
            case "com.apple.TextEdit": name = "TextEdit"
            case "com.apple.finder": name = "Finder"
            case "com.apple.Preview": name = "Preview"
            case "com.apple.Safari": name = "Safari"
            case "com.apple.Notes": name = "Notes"
            default: return nil
            }
            let goal = entry.goal.lowercased()
            let move = "move \(name.lowercased()) "
            guard let position = Position.allCases.first(where: {
                goal == move + $0.rawValue || goal == move + "to the " + $0.rawValue ||
                    goal == move + "to " + $0.rawValue
            }) else { return nil }
            self.bundle = bundle
            self.name = name
            self.position = position
        }
    }

    private struct Attempt {
        let conversation: UUID
        let entry: UUID
        let choice: Choice
        var verified = false
    }

    private struct Evidence: Equatable {
        let conversation: UUID
        let entry: UUID
        let updatedAt: Date
        let choice: Choice

        func matches(_ chat: Conversation) -> Bool {
            guard conversation == chat.id, let source = chat.entries.first(where: { $0.id == entry }) else {
                return false
            }
            return source.updatedAt == updatedAt && source.status == .completed &&
                source.steps.count == 1 && source.steps.first?.verification == .verified && Choice(source) == choice
        }
    }

    struct Suggestion: Equatable {
        let bundle: String
        let name: String
        let text: String
        fileprivate let entries: [UUID]
        fileprivate let revision: UUID
    }

    @Published private(set) var enabled = false
    @Published private var recent: [Evidence] = []
    private var attempt: Attempt?

    func setEnabled(_ value: Bool, in store: ConversationStore) {
        enabled = value && available(store)
        if !enabled { forget() }
    }

    func forget() {
        attempt = nil
        if !recent.isEmpty { recent = [] }
    }

    private func available(_ store: ConversationStore) -> Bool {
        !store.isPrivate && store.ownsHistory && store.failure == nil && !store.unsavedFinish &&
            (store.loadState == .readable || store.loadState == .empty)
    }

    func begin(draft: GoalDraft, turn: ConversationTurn, in store: ConversationStore) {
        attempt = nil
        guard enabled, available(store), draft.isTypedSubmission(draft.text),
              let chat = store.selectedConversation, let entry = chat.entries.last,
              entry.id == turn.entryID, entry.status == .running,
              entry.goal == draft.text.trimmingCharacters(in: .whitespacesAndNewlines),
              let choice = Choice(entry) else { return }
        attempt = Attempt(conversation: chat.id, entry: entry.id, choice: choice)
    }

    /// Called only inside the local, non-sensitive, same-window execution gate.
    /// The action can veto the user's choice, never supply one.
    func observe(_ action: DesktopAction, result: DesktopResult, target: DesktopTarget, turn: ConversationTurn?) {
        guard let pending = attempt else { return }
        guard !pending.verified, turn?.entryID == pending.entry, turn?.usedAppNotes == false,
              target.window != nil, pending.choice.bundle == target.bundle,
              action.kind == "move_window", action.args.app?.lowercased() == pending.choice.name.lowercased(),
              action.args.position == pending.choice.position.rawValue,
              result.ok, result.verified, !result.partialChange, result.dispatchCertainty == .observedEffect else {
            attempt = nil
            return
        }
        attempt?.verified = true
    }

    func finish(_ turn: ConversationTurn, in store: ConversationStore) {
        defer { attempt = nil }
        guard let pending = attempt, pending.verified, pending.entry == turn.entryID, !turn.usedAppNotes,
              available(store), let chat = store.selectedConversation, chat.id == pending.conversation,
              let entry = chat.entries.last, entry.id == pending.entry else { return }
        let evidence = Evidence(conversation: chat.id, entry: entry.id, updatedAt: entry.updatedAt, choice: pending.choice)
        guard evidence.matches(chat) else { return }
        if let last = recent.last, last.entry != entry.id, last.choice == pending.choice, last.matches(chat) {
            recent = [last, evidence]
        } else {
            recent = [evidence]
        }
    }

    func suggestion(in store: ConversationStore, notes: AppNotes) -> Suggestion? {
        guard enabled, available(store), recent.count == 2, let choice = recent.last?.choice,
              let chat = store.selectedConversation, recent.allSatisfy({ $0.matches(chat) }),
              !notes.storageUnavailable, !notes.normalOptOutPendingSave else { return nil }
        if let library = notes.library {
            guard library.bundle == choice.bundle, !library.normalTasksEnabled,
                  !library.notes.contains(where: { note in Position.allCases.contains { $0.note == note.text } })
            else { return nil }
        }
        return Suggestion(bundle: choice.bundle, name: choice.name, text: choice.position.note,
                          entries: recent.map(\.entry), revision: notes.revision)
    }

    func decline(_ suggestion: Suggestion) {
        guard suggestion.entries == recent.map(\.entry) else { return }
        forget()
    }
}

extension AppNotes {
    func savePreference(_ reviewed: PreferenceLearning.Suggestion, in store: ConversationStore) throws {
        guard preferenceLearning.suggestion(in: store, notes: self) == reviewed,
              (try? store.taskRevision()) != nil else { throw Failure.unavailable }
        try save(reviewed.text, id: nil, bundle: reviewed.bundle, name: reviewed.name)
    }
}
