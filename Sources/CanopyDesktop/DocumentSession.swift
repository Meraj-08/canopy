import AppKit
import ApplicationServices
import Darwin

public enum DraftError: LocalizedError, Equatable, Sendable {
    case invalid, repeated, changed, storage, delivery, editorChanged

    public var errorDescription: String? {
        switch self {
        case .invalid: "Enter a nonempty plain-text draft of at most 64 KiB."
        case .repeated: "This draft session has already advanced. Inspect the existing draft."
        case .changed: "The original draft changed or is missing. No further action taken."
        case .editorChanged: "TextEdit contents differ from the saved draft. Inspect the document before continuing."
        case .storage: "Cannot create a private file in Canopy’s Drafts folder."
        case .delivery: "The draft was saved, but TextEdit did not confirm delivery."
        }
    }
}

/// Local delivery diagnostics. Only fixed categories survive each observation.
public struct DraftDeliveryDiagnostics: Equatable, Sendable {
    public enum ForegroundFailure: String, Equatable, Sendable {
        case terminated, missingForeground, otherApp, differentTextEdit
    }

    public enum Outcome: Equatable, Sendable {
        case noEditor, diskChanged, awaitingWindow, readbackUnavailable, editorChanged, editorExact, diskAndForegroundOnly
        case beforeReadback(ForegroundFailure)
        case lostDuringReadback(ForegroundFailure)

        public var label: String {
            switch self {
            case .beforeReadback(let reason): "beforeReadback.\(reason.rawValue)"
            case .lostDuringReadback(let reason): "lostDuringReadback.\(reason.rawValue)"
            default: String(describing: self)
            }
        }
    }

    private var outcomes: [Outcome] = []
    private var truncated = false

    public init() {}

    public mutating func record(_ outcome: Outcome) {
        guard outcomes.count < 30 else {
            truncated = true
            return
        }
        outcomes.append(outcome)
    }

    // Sample foreground once. A matching bundle never substitutes for instance equality.
    public mutating func checkForeground<App: Equatable>(
        editor: App, terminated: Bool, frontmost: @autoclosure () -> App?,
        afterReadback: Bool, isTextEdit: (App) -> Bool
    ) -> Bool {
        let failure: ForegroundFailure
        if terminated {
            failure = .terminated
        } else if let front = frontmost() {
            if front == editor { return true }
            failure = isTextEdit(front) ? .differentTextEdit : .otherApp
        } else {
            failure = .missingForeground
        }
        record(afterReadback ? .lostDuringReadback(failure) : .beforeReadback(failure))
        return false
    }

    public var lastOutcome: Outcome? { truncated ? nil : outcomes.last }
    public var attemptCount: Int { outcomes.count }
    public var isTruncated: Bool { truncated }

    public var summary: String {
        guard !outcomes.isEmpty else { return "Delivery attempts=0 transitions=0" }
        var runs: [String] = []
        var start = 0
        while start < outcomes.count {
            let outcome = outcomes[start]
            var end = start + 1
            while end < outcomes.count && outcomes[end] == outcome { end += 1 }
            runs.append("\(outcome.label) x\(end - start)")
            start = end
        }
        let suffix = truncated ? " (truncated)" : ""
        return "Delivery attempts=\(outcomes.count) transitions=\(max(0, runs.count - 1))\(suffix) " +
            runs.joined(separator: " -> ")
    }
}

/// A single, user-approved draft. Only verification may be retried.
@MainActor
public final class DocumentSession {
    private struct Draft {
        let url: URL
        let bytes: Data
        let device: dev_t
        let inode: ino_t

        func matches() -> Bool {
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { return false }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_dev == device, info.st_ino == inode,
                  info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
                  info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
                  info.st_size == bytes.count else { return false }
            return (try? file.read(upToCount: bytes.count + 1)) == bytes
        }
    }

    private let support: URL?
    private var draft: Draft?
    private var attempted = false
    private var editor: NSRunningApplication?
    private var requireWindow = false
    private var editorChanged = false
    private var delivery = DraftDeliveryDiagnostics()
    public var deliverySummary: String { delivery.summary }
    public var deliveryOutcome: DraftDeliveryDiagnostics.Outcome? { delivery.lastOutcome }
    public var filename: String? { draft?.url.lastPathComponent }
    public var draftURL: URL? { draft?.url }
    public private(set) var evidence = "No draft prepared."

    public init() {
        support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    public init(support: URL) { self.support = support }

    public func prepare(text: String) throws {
        try Task.checkCancellation()
        guard draft == nil else { throw DraftError.repeated }
        guard text.utf8.count <= 65536, !text.utf8.contains(0),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DraftError.invalid }
        guard let support else { throw DraftError.storage }
        // Pin each directory before descending so a substituted symlink cannot redirect writes.
        let base = Darwin.open(support.path, O_DIRECTORY | O_RDONLY | O_CLOEXEC)
        guard base >= 0 else { throw DraftError.storage }
        defer { Darwin.close(base) }
        let app = try Self.directory("Canopy", under: base)
        defer { Darwin.close(app) }
        let folder = try Self.directory("Drafts", under: app)
        defer { Darwin.close(folder) }

        let bytes = Data(text.utf8)
        let name = "Draft-\(UUID().uuidString).txt"
        let url = support.appendingPathComponent("Canopy/Drafts").appendingPathComponent(name)
        try Task.checkCancellation()
        let fd = openat(folder, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DraftError.storage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw DraftError.storage }
        do {
            try handle.write(contentsOf: bytes)
            try handle.synchronize()
        } catch {
            // Remove only our own incomplete file, never another file under a reused name.
            var current = stat()
            if fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
               current.st_dev == info.st_dev, current.st_ino == info.st_ino {
                unlinkat(folder, name, 0)
            }
            throw DraftError.storage
        }
        let saved = Draft(url: url, bytes: bytes, device: info.st_dev, inode: info.st_ino)
        draft = saved
        guard saved.matches() else { throw DraftError.changed }
        evidence = "Verified \(name) on disk. TextEdit has not been requested."
    }

    private static func directory(_ name: String, under parent: Int32) throws -> Int32 {
        guard mkdirat(parent, name, 0o700) == 0 || errno == EEXIST else { throw DraftError.storage }
        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DraftError.storage }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o022 == 0 else {
            Darwin.close(fd)
            throw DraftError.storage
        }
        return fd
    }

    public func open() async throws {
        try Task.checkCancellation()
        guard !attempted else { throw DraftError.repeated }
        guard let draft, draft.matches() else { throw DraftError.changed }
        let application = URL(fileURLWithPath: "/System/Applications/TextEdit.app")
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        config.addsToRecentItems = false
        requireWindow = AXIsProcessTrusted()
        attempted = true
        evidence = "Draft saved. TextEdit delivery is uncertain."
        let result = try await NSWorkspace.shared.open([draft.url], withApplicationAt: application, configuration: config)
        guard result.bundleIdentifier == MacApp.textEdit.bundle else { throw DraftError.delivery }
        editor = result
        try Task.checkCancellation()
    }

    public func verified() async throws -> Bool {
        try Task.checkCancellation()
        guard let draft else { return false }
        guard !editorChanged else {
            delivery.record(.editorChanged)
            throw DraftError.editorChanged
        }
        guard draft.matches() else {
            delivery.record(.diskChanged)
            evidence = "Original draft unavailable or changed."
            throw DraftError.changed
        }
        guard let editor else {
            delivery.record(.noEditor)
            evidence = "Disk content matches. TextEdit foreground not verified."
            return false
        }
        guard checkForeground(editor, afterReadback: false) else {
            evidence = "Disk content matches. TextEdit foreground not verified."
            return false
        }
        if requireWindow || AXIsProcessTrusted() {
            requireWindow = true
            let pid = editor.processIdentifier
            let read = Task.detached {
                DraftEditorReadback.inspect(pid: pid, url: draft.url, expected: draft.bytes)
            }
            let result = await withTaskCancellationHandler {
                await read.value
            } onCancel: {
                read.cancel()
            }
            try Task.checkCancellation()
            guard draft.matches() else {
                delivery.record(.diskChanged)
                evidence = "Original draft unavailable or changed."
                throw DraftError.changed
            }
            guard checkForeground(editor, afterReadback: true) else {
                evidence = "TextEdit foreground changed during draft verification."
                return false
            }
            guard try acceptEditorReadback(result) else { return false }
            evidence = "Verified exact draft contents on disk and in TextEdit · \(draft.url.lastPathComponent)"
        } else {
            delivery.record(.diskAndForegroundOnly)
            evidence = "Verified disk contents, URL delivery and TextEdit foreground · \(draft.url.lastPathComponent). Editor focus and contents unconfirmed without Accessibility."
        }
        return true
    }

    private func checkForeground(_ editor: NSRunningApplication, afterReadback: Bool) -> Bool {
        delivery.checkForeground(editor: editor, terminated: editor.isTerminated,
                                 frontmost: NSWorkspace.shared.frontmostApplication,
                                 afterReadback: afterReadback) { $0.bundleIdentifier == MacApp.textEdit.bundle }
    }

    /// Only the exact bytes delivered by this session may be used by a later
    /// export. An edit or replacement invalidates the handoff.
    public func verifiedText() async throws -> String {
        guard try await verified(), let draft, draft.matches() else { throw DraftError.changed }
        return String(decoding: draft.bytes, as: UTF8.self)
    }

    func acceptEditorReadback(_ result: DraftEditorReadback) throws -> Bool {
        guard !editorChanged else {
            delivery.record(.editorChanged)
            throw DraftError.editorChanged
        }
        switch result {
        case .exact:
            delivery.record(.editorExact)
            return true
        case .unavailable, .awaitingWindow:
            delivery.record(result == .awaitingWindow ? .awaitingWindow : .readbackUnavailable)
            evidence = "Could not verify the contents of the focused TextEdit draft."
            return false
        case .different:
            delivery.record(.editorChanged)
            editorChanged = true
            evidence = DraftError.editorChanged.localizedDescription
            throw DraftError.editorChanged
        }
    }
}
