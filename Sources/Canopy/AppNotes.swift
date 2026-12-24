import CanopyBrainClient
import Foundation
import SwiftUI

@MainActor
final class AppNotes: ObservableObject {
    struct Note: Codable, Equatable, Identifiable {
        let id: UUID
        let text: String
    }

    struct Library: Codable, Equatable {
        let bundle: String
        let name: String
        var enabled = false
        var notes: [Note] = []
    }

    struct Review {
        let target: DesktopTarget
        let goal: String
        let revision: UUID
        let notes: [Note]
    }

    enum Failure: LocalizedError, Equatable {
        case invalidNote, limit, unavailable, invalidApp

        var errorDescription: String? {
            switch self {
            case .invalidNote: "Enter a note with 1–1,000 characters."
            case .limit: "Remove a note before adding another. The limit is five."
            case .unavailable: "App notes storage is unavailable."
            case .invalidApp: "Choose an eligible app. Clear existing app notes before choosing a different app."
            }
        }
    }

    @Published private(set) var library: Library?
    @Published private(set) var storageUnavailable = false
    /// Set by the notes task while a normal task is using notes. Nil otherwise.
    @Published private(set) var activeTaskAppName: String?
    /// Set when a task starts with the notes opt-in on but notes are left out. Cleared on the next task.
    @Published private(set) var taskNotice: String?
    private(set) var revision = UUID()
    private let storage: any SecretStoring
    private let account = "app-notes-v1"

    init(storage: any SecretStoring) {
        self.storage = storage
        do {
            if let value = try storage.getSecret(for: account) {
                library = try JSONDecoder().decode(Library.self, from: Data(value.utf8))
            }
        } catch {
            storageUnavailable = true
        }
    }

    func save(_ text: String, id: UUID?, bundle: String, name: String) throws {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 1_000 else { throw Failure.invalidNote }
        guard CapturePrivacyFilter().allowsWindow(bundleID: bundle),
              library == nil || library?.bundle == bundle else { throw Failure.invalidApp }
        var next = library ?? Library(bundle: bundle, name: name)
        if let id {
            guard let index = next.notes.firstIndex(where: { $0.id == id }) else { throw Failure.unavailable }
            next.notes[index] = Note(id: id, text: value)
        } else {
            guard next.notes.count < 5 else { throw Failure.limit }
            next.notes.append(Note(id: UUID(), text: value))
        }
        try commit(next)
    }

    /// After the saved notes were deleted in Settings.
    func reload() {
        revision = UUID()
        do {
            library = try storage.getSecret(for: account).map { try JSONDecoder().decode(Library.self, from: Data($0.utf8)) }
            storageUnavailable = false
        } catch {
            library = nil
            storageUnavailable = true
        }
    }

    func setEnabled(_ enabled: Bool) throws {
        guard var next = library, next.enabled != enabled else { return }
        next.enabled = enabled
        try commit(next)
    }

    func remove(_ id: UUID) throws {
        guard var next = library, next.notes.contains(where: { $0.id == id }) else { return }
        next.notes.removeAll { $0.id == id }
        if next.notes.isEmpty { try clear() }
        else { try commit(next) }
    }

    func clear() throws {
        do { try storage.deleteSecret(for: account) }
        catch { throw Failure.unavailable }
        revision = UUID()
        library = nil
        storageUnavailable = false
    }

    private func commit(_ next: Library) throws {
        guard !storageUnavailable else { throw Failure.unavailable }
        do {
            let data = try JSONEncoder().encode(next)
            try storage.setSecret(String(decoding: data, as: UTF8.self), for: account)
        } catch { throw Failure.unavailable }
        revision = UUID()
        library = next
    }

    func review(target: DesktopTarget?, goal: String, isPrivate: Bool) -> Review? {
        guard !isPrivate, let target, target.window != nil, let library, library.enabled,
              target.bundle == library.bundle, !library.notes.isEmpty,
              !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Review(target: target, goal: goal, revision: revision, notes: library.notes)
    }

    func request(for review: Review, selected: Set<UUID>, target: DesktopTarget?,
                 goal: String, isPrivate: Bool) -> String? {
        guard review.revision == revision, review.target == target, review.goal == goal,
              let current = self.review(target: target, goal: goal, isPrivate: isPrivate),
              !selected.isEmpty, selected.isSubset(of: Set(current.notes.map(\.id))) else { return nil }
        let notes = current.notes.filter { selected.contains($0.id) }.map(\.text)
        let formatted = notes.map { "• " + $0 }.joined(separator: "\n")
        return """
        Goal:
        \(goal.trimmingCharacters(in: .whitespacesAndNewlines))

        User-selected preview notes for \(review.target.bundle):
        \(formatted)
        """
    }
}
