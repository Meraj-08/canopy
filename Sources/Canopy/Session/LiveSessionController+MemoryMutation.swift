import CanopyBrainClient
import Foundation

/// A short-lived edit proposal, never a conversation turn or a task grant.
struct MemoryMutationPreview {
    enum Source: Equatable {
        case conversation(ConversationMemory, revision: Data)
        case appNote(AppNotes.Note, revision: UUID, target: DesktopTarget)

        var value: String {
            switch self {
            case .conversation(let item, _): item.fact ?? ""
            case .appNote(let note, _, _): note.text
            }
        }

        var scope: String {
            switch self {
            case .conversation: "This conversation (original task stays in History)"
            case .appNote(_, _, let target): "App note for \(target.bundle)"
            }
        }
    }

    let source: Source
    let replacement: String?
    let generation: Int
    let expires = ContinuousClock.now.advanced(by: .seconds(90))
    let confirmation = "confirm memory change " + UUID().uuidString.prefix(6).lowercased()

    var message: String {
        let change = replacement.map { "Change “\(source.value)” to “\($0)”" } ?? "Forget “\(source.value)”"
        return "\(source.scope) · \(change)? Type “\(confirmation)” or “cancel memory change”."
    }
}

extension LiveSessionController {
    func routeLocalMemoryMutation(_ text: String, mode: BrainExecutionMode, typed: Bool) -> Bool? {
        let previous = memoryMutationPreview
        memoryMutationPreview = nil
        guard let request = MemoryMutation.parse(text, reviewing: previous != nil) else {
            if let previous { clearLocalMemoryReply(matching: previous.message) }
            return nil
        }
        historyQueryDay = nil
        guard canRecord, mode == activeMode, !external, currentTurn == nil, pendingApproval == nil,
              pausedTask == nil, grant == nil, !micEnabled, !isLiveStreaming, lesson == nil,
              lessonResume == nil, correctionPhase == .idle else { return false }
        guard mode != .dryRun else {
            showLocalMemoryReply("Memory changes are unavailable in plan-only mode.")
            leavePlanOnly()
            return false
        }
        guard typed, !conversations.isPrivate else {
            showLocalMemoryReply("Type memory changes yourself in a saved conversation.")
            return false
        }

        switch request {
        case .invalid:
            showLocalMemoryReply("Quote one complete fact. Try ‘forget “old fact”’ or ‘change memory “old fact” to “new fact”’.")
            return false
        case .cancel:
            showLocalMemoryReply("No memory change is pending.")
            return true
        case .change(let scope, let target, let replacement):
            guard ConversationMemory.validCorrection(target),
                  replacement.map(ConversationMemory.validCorrection) ?? true else {
                showLocalMemoryReply("Use a short, safe fact and a different replacement.")
                return false
            }
            guard let source = memoryMutationSource(scope, matching: target, replacingWith: replacement),
                  source.value != replacement, ConversationMemory.validCorrection(source.value) else {
                showLocalMemoryReply("I couldn’t match exactly one saved fact in this scope. Nothing changed.")
                return false
            }
            let preview = MemoryMutationPreview(source: source, replacement: replacement, generation: generation)
            memoryMutationPreview = preview
            showLocalMemoryReply(preview.message)
            memoryMutationExpiry = Task { [weak self, expires = preview.expires] in
                do { try await Task.sleep(until: expires, clock: .continuous) }
                catch { return }
                self?.expireMemoryMutation(at: expires)
            }
            return true
        case .confirm(let suffix):
            guard let previous, previous.confirmation == "confirm memory change " + suffix,
                  previous.generation == generation, ContinuousClock.now < previous.expires,
                  taskView.state == .ended(.reply(previous.message)), applyMemoryMutation(previous) else {
                showLocalMemoryReply("I couldn’t verify or save that change. Review it again.")
                return false
            }
            showLocalMemoryReply(previous.replacement == nil ? "Forgot the saved fact." : "Updated the saved fact.")
            return true
        }
    }

    func expireMemoryMutation(at deadline: ContinuousClock.Instant) {
        guard let preview = memoryMutationPreview, preview.expires == deadline else { return }
        memoryMutationPreview = nil
        let message = preview.message
        guard taskView.state == .ended(.reply(message)), canRecord else {
            clearLocalMemoryReply(matching: message)
            return
        }
        showLocalMemoryReply("Memory change expired. Nothing changed.")
    }

    private func memoryMutationSource(_ scope: MemoryMutation.Scope, matching target: String,
                                      replacingWith replacement: String?) -> MemoryMutationPreview.Source? {
        func conflicts(_ value: String?) -> Bool {
            guard let value else { return false }
            return value.caseInsensitiveCompare(target) == .orderedSame ||
                replacement?.caseInsensitiveCompare(value) == .orderedSame
        }
        switch scope {
        case .conversation:
            let matches = conversations.selectedMemory.filter { conflicts($0.fact) }
            guard matches.count == 1, let item = matches.first, item.fact?.caseInsensitiveCompare(target) == .orderedSame,
                  let revision = try? conversations.taskRevision() else { return nil }
            return .conversation(item, revision: revision)
        case .appNote:
            guard !appNotes.storageUnavailable, !appNotes.normalOptOutPendingSave,
                  let review = appNotes.review(target: foreground(), goal: target, isPrivate: conversations.isPrivate)
            else { return nil }
            let matches = review.notes.filter { conflicts($0.text) }
            guard matches.count == 1, let note = matches.first, note.text.caseInsensitiveCompare(target) == .orderedSame,
                  review.notes.filter({ $0.id == note.id }).count == 1 else { return nil }
            return .appNote(note, revision: review.revision, target: review.target)
        }
    }

    private func applyMemoryMutation(_ preview: MemoryMutationPreview) -> Bool {
        switch preview.source {
        case .conversation(let item, let revision):
            guard memoryMutationSource(.conversation, matching: preview.source.value,
                                       replacingWith: preview.replacement) == preview.source else { return false }
            return conversations.updateMemory(item, fact: preview.replacement, revision: revision)
        case .appNote(let note, _, let target):
            guard memoryMutationSource(.appNote, matching: note.text, replacingWith: preview.replacement) == preview.source,
                  let library = appNotes.library else { return false }
            do {
                try appNotes.verifyPersistedLibrary()
                if let replacement = preview.replacement {
                    try appNotes.save(replacement, id: note.id, bundle: target.bundle, name: library.name)
                } else {
                    try appNotes.remove(note.id)
                }
                return true
            } catch { return false }
        }
    }
}
