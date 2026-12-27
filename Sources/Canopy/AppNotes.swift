import AppKit
import CanopyBrainClient
import Foundation
import SwiftUI

@MainActor
final class AppNotes: ObservableObject {
    static let windowChanged = "Pip stopped because the window changed while using your notes."

    struct Note: Codable, Equatable, Identifiable {
        let id: UUID
        let text: String
    }

    struct Library: Codable, Equatable {
        let bundle: String
        let name: String
        var enabled = false
        var normalTasksEnabled = false
        var notes: [Note] = []

        private enum CodingKeys: String, CodingKey {
            case bundle, name, enabled, normalTasksEnabled, notes
        }

        init(bundle: String, name: String) {
            self.bundle = bundle
            self.name = name
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            bundle = try values.decode(String.self, forKey: .bundle)
            name = try values.decode(String.self, forKey: .name)
            enabled = try values.decode(Bool.self, forKey: .enabled)
            normalTasksEnabled = try values.decodeIfPresent(Bool.self, forKey: .normalTasksEnabled) ?? false
            notes = try values.decode([Note].self, forKey: .notes)
        }
    }

    struct TaskContext: Equatable {
        let target: DesktopTarget
        let appName: String
        let texts: [String]
        let revision: UUID
        let company: String?
    }

    struct Review {
        let target: DesktopTarget
        let goal: String
        let revision: UUID
        let notes: [Note]
    }

    enum Failure: LocalizedError, Equatable {
        case invalidNote, secret, limit, unavailable, invalidApp, previewUnavailable

        var errorDescription: String? {
            switch self {
            case .invalidNote: "Enter a note with 1–1,000 characters."
            case .secret: "This note may contain a password, code or card number. Remove it and try again."
            case .limit: "Remove a note before adding another. The limit is five."
            case .unavailable: "App notes storage is unavailable."
            case .invalidApp: "Choose an eligible app. Clear existing app notes before choosing a different app."
            case .previewUnavailable: "Pip didn’t send your notes. Review them again in the intended app and choose a model allowed to use them."
            }
        }
    }

    let preferenceLearning = PreferenceLearning()
    @Published private(set) var library: Library?
    @Published private(set) var storageUnavailable = false
    /// Set by the notes task while a normal task is using notes. Nil otherwise.
    @Published private(set) var activeTaskAppName: String?
    /// Set when a task starts with the notes opt-in on but notes are left out. Cleared on the next task.
    @Published private(set) var taskNotice: String?
    @Published private(set) var normalOptOutPendingSave = false
    private(set) var revision = UUID()
    private var activeTaskID: UUID?
    private var activeTaskRevocation: (() -> Void)?
    private var appActivationObserver: NSObjectProtocol?
    private let storage: any SecretStoring
    private let account = "app-notes-v1"

    init(storage: any SecretStoring) {
        self.storage = storage
        do {
            library = try readLibrary()
        } catch {
            storageUnavailable = true
        }
    }

    private func readLibrary() throws -> Library? {
        try storage.getSecret(for: account).map { try JSONDecoder().decode(Library.self, from: Data($0.utf8)) }
    }

    func savePreference(_ reviewed: PreferenceLearning.Suggestion, in store: ConversationStore) throws {
        guard preferenceLearning.suggestion(in: store, notes: self) == reviewed,
              (try? store.taskRevision()) != nil else { throw Failure.unavailable }
        try verifyPersistedLibrary()
        try save(reviewed.text, id: nil, bundle: reviewed.bundle, name: reviewed.name)
    }

    /// A review pins the in-memory revision. Another process can still replace
    /// or delete the persisted copy, so recheck it immediately before writing.
    func verifyPersistedLibrary() throws {
        let persisted: Library?
        do {
            persisted = try readLibrary()
        } catch {
            storageUnavailable = true
            updateLibrary(nil)
            throw Failure.unavailable
        }
        guard persisted == library else {
            updateLibrary(persisted)
            throw Failure.unavailable
        }
    }

    func save(_ text: String, id: UUID?, bundle: String, name: String) throws {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 1_000 else { throw Failure.invalidNote }
        guard RequestGuard.allows(value) else { throw Failure.secret }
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
        preferenceLearning.forget()
        revision = UUID()
        do {
            library = try readLibrary()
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

    func setNormalTasksEnabled(_ enabled: Bool) throws {
        guard var next = library,
              next.normalTasksEnabled != enabled || (!enabled && normalOptOutPendingSave) else { return }
        next.normalTasksEnabled = enabled
        do {
            try commit(next)
        } catch {
            if !enabled {
                normalOptOutPendingSave = true
                if library != next { updateLibrary(next) }
            }
            throw error
        }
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
        normalOptOutPendingSave = false
        updateLibrary(nil)
        storageUnavailable = false
    }

    private func commit(_ next: Library) throws {
        guard !storageUnavailable else { throw Failure.unavailable }
        do {
            let data = try JSONEncoder().encode(next)
            try storage.setSecret(String(decoding: data, as: UTF8.self), for: account)
        } catch { throw Failure.unavailable }
        normalOptOutPendingSave = false
        updateLibrary(next)
    }

    private func updateLibrary(_ next: Library?) {
        preferenceLearning.forget()
        revision = UUID()
        library = next
        activeTaskRevocation?()
    }

    func taskContext(target: DesktopTarget?, currentTarget: DesktopTarget?, isPrivate: Bool,
                     revision expectedRevision: UUID, providers: [String],
                     selection: (Review, Set<UUID>)? = nil,
                     allowedCompany: @MainActor (String) -> Bool) -> TaskContext? {
        guard revision == expectedRevision, !isPrivate, let library,
              let target, target.window != nil, currentTarget == target, target.bundle == library.bundle,
              CapturePrivacyFilter().allowsWindow(bundleID: target.bundle), !providers.isEmpty else { return nil }
        let texts: [String]
        if let (review, selected) = selection {
            guard let verified = selectedTexts(for: review, selected: selected, target: target,
                                               goal: review.goal, isPrivate: false) else { return nil }
            texts = verified
        } else {
            guard library.normalTasksEnabled, !library.notes.isEmpty else { return nil }
            texts = library.notes.map(\.text)
        }
        guard texts.allSatisfy({ $0.utf8.count <= 16_000 && RequestGuard.allows($0) }),
              RequestGuard.allows(texts.joined(separator: "\n")) else {
            return nil
        }
        let localVendors: Set<String> = ["ollama", "lmstudio", "vllm"]
        let firstPartyVendors: Set<String> = ["openai", "anthropic", "gemini"]
        var company: String?
        for provider in providers {
            let vendor = String(provider.prefix(while: { $0 != ":" }))
            if localVendors.contains(vendor) { continue }
            guard firstPartyVendors.contains(vendor), allowedCompany(provider),
                  company == nil || company == vendor else { return nil }
            company = vendor
        }
        return TaskContext(target: target, appName: library.name, texts: texts,
                           revision: revision, company: company)
    }

    func sendTask(_ goal: String, on connection: BrainConnection, replyID: String? = nil, target: DesktopTarget?,
                  revision expectedRevision: UUID, providers: [String],
                  selection: (Review, Set<UUID>)?,
                  onlineAllowed: @escaping @MainActor (String) -> Bool,
                  isRunning: @escaping @MainActor () -> Bool,
                  currentTarget: @escaping @MainActor () -> DesktopTarget?,
                  isPrivate: @escaping @MainActor () -> Bool,
                  willAttach: @escaping @MainActor (String) -> Void,
                  revoke: @escaping @MainActor () -> Void) async throws {
        let expectedNotes = !isPrivate() && library?.normalTasksEnabled == true
        func sendWithoutNotes() async throws {
            guard selection == nil else { throw Failure.previewUnavailable }
            if expectedNotes {
                taskNotice = "Your notes were not used for this task."
            }
            try await connection.sendTextRequest(goal, replyID: replyID)
        }
        guard let target, selection != nil || library?.normalTasksEnabled == true else {
            return try await sendWithoutNotes()
        }
        let supportsNotes = await connection.supportsAppNotes
        guard isRunning() else { throw CancellationError() }
        guard supportsNotes,
              let context = taskContext(target: target, currentTarget: target, isPrivate: isPrivate(),
                                        revision: expectedRevision, providers: providers, selection: selection,
                                        allowedCompany: onlineAllowed) else {
            return try await sendWithoutNotes()
        }
        guard currentTarget() == target else { throw CancellationError() }
        let onlineProviders = context.company.map { company in
            providers.filter { $0.hasPrefix(company + ":") }
        } ?? []
        let current: @MainActor @Sendable () -> Bool = {
            !isPrivate() && currentTarget() == context.target && onlineProviders.allSatisfy { onlineAllowed($0) }
        }
        let id = trackTask(context, isRunning: isRunning, isCurrent: current, revoke: revoke)
        do {
            try await connection.sendTextRequest(goal, appNotesBundle: context.target.bundle,
                                                 appNotes: context.texts, appNotesCompany: context.company,
                                                 reviewedAppNotes: selection != nil) {
                guard isRunning(), self.revision == context.revision, current() else { return false }
                willAttach(context.appName)
                return true
            }
        } catch {
            if activeTaskID == id { activeTaskRevocation?() }
            throw error
        }
    }

    func clearTaskNotice() {
        taskNotice = nil
    }

    func finishWithoutUsingNotes() {
        if let activeTaskID { finishTask(activeTaskID) }
        taskNotice = "Your notes were not used for this task."
    }

    @discardableResult
    func trackTask(_ context: TaskContext, isRunning: @escaping @MainActor () -> Bool,
                   isCurrent: @escaping @MainActor () -> Bool,
                   revoke: @escaping @MainActor () -> Void) -> UUID {
        if let activeTaskID { finishTask(activeTaskID) }
        let id = UUID()
        activeTaskID = id
        activeTaskAppName = context.appName
        activeTaskRevocation = { [weak self] in
            guard let self, self.activeTaskID == id else { return }
            self.finishTask(id)
            if isRunning() { revoke() }
        }
        appActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self, targetPID = context.target.pid] notification in
            let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?
                .processIdentifier
            MainActor.assumeIsolated {
                guard let self, self.activeTaskID == id,
                      activatedPID != targetPID || !isCurrent() else { return }
                self.activeTaskRevocation?()
            }
        }
        Task { @MainActor [weak self] in
            while let self, self.activeTaskID == id {
                guard isRunning() else {
                    self.finishTask(id)
                    return
                }
                guard self.revision == context.revision, isCurrent() else {
                    self.activeTaskRevocation?()
                    return
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
        return id
    }

    private func finishTask(_ id: UUID) {
        guard activeTaskID == id else { return }
        if let appActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(appActivationObserver)
            self.appActivationObserver = nil
        }
        activeTaskID = nil
        activeTaskRevocation = nil
        activeTaskAppName = nil
    }

    func review(target: DesktopTarget?, goal: String, isPrivate: Bool) -> Review? {
        guard !isPrivate, let target, target.window != nil, let library, library.enabled,
              target.bundle == library.bundle, !library.notes.isEmpty,
              !goal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Review(target: target, goal: goal, revision: revision, notes: library.notes)
    }

    func request(for review: Review, selected: Set<UUID>, target: DesktopTarget?,
                 goal: String, isPrivate: Bool) -> String? {
        guard let notes = selectedTexts(for: review, selected: selected, target: target,
                                        goal: goal, isPrivate: isPrivate) else { return nil }
        let formatted = notes.map { "• " + $0 }.joined(separator: "\n")
        return """
        Goal:
        \(goal.trimmingCharacters(in: .whitespacesAndNewlines))

        User-selected preview notes for \(review.target.bundle):
        \(formatted)
        """
    }

    private func selectedTexts(for review: Review, selected: Set<UUID>, target: DesktopTarget?,
                               goal: String, isPrivate: Bool) -> [String]? {
        guard review.revision == revision, review.target == target, review.goal == goal,
              let current = self.review(target: target, goal: goal, isPrivate: isPrivate),
              !selected.isEmpty, selected.isSubset(of: Set(current.notes.map(\.id))) else { return nil }
        let notes = current.notes.filter { selected.contains($0.id) }.map(\.text)
        return notes.allSatisfy(RequestGuard.allows) ? notes : nil
    }
}
