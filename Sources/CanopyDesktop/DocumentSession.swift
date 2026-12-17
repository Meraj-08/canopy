import AppKit
import ApplicationServices
import Darwin

enum DraftError: LocalizedError {
    case invalid, repeated, changed, storage, delivery, editorContentChanged

    var errorDescription: String? {
        switch self {
        case .invalid: "Enter a nonempty plain-text draft of at most 64 KiB."
        case .repeated: "This draft session has already advanced. Inspect the existing draft."
        case .changed: "The original draft changed or is missing. No further action taken."
        case .editorContentChanged: "TextEdit does not show the exact saved draft. Inspect the document before continuing."
        case .storage: "Cannot create a private file in Canopy’s Drafts folder."
        case .delivery: "The draft was saved, but TextEdit did not confirm delivery."
        }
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
    private var readbackMismatch = false
    public var filename: String? { draft?.url.lastPathComponent }
    public private(set) var evidence = "No draft prepared."

    public init() {
        support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    }

    init(support: URL) { self.support = support }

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
        guard !readbackMismatch else { throw DraftError.editorContentChanged }
        guard draft.matches() else {
            evidence = "Original draft unavailable or changed."
            throw DraftError.changed
        }
        guard let editor, !editor.isTerminated, NSWorkspace.shared.frontmostApplication == editor else {
            evidence = "Disk content matches. TextEdit foreground not verified."
            return false
        }
        if requireWindow || AXIsProcessTrusted() {
            requireWindow = true
            let pid = editor.processIdentifier
            let expected = draft.url
            let bytes = draft.bytes
            let read = Task.detached {
                DraftEditorReadback.read(pid: pid, document: expected, bytes: bytes)
            }
            let inspection = await withTaskCancellationHandler(operation: { await read.value }, onCancel: { read.cancel() })
            try Task.checkCancellation()
            guard !editor.isTerminated, NSWorkspace.shared.frontmostApplication == editor else {
                evidence = "Could not verify the focused TextEdit draft."
                return false
            }
            guard draft.matches() else {
                evidence = "Original draft unavailable or changed."
                throw DraftError.changed
            }
            guard try acceptReadback(inspection) else { return false }
            evidence = "Verified exact draft contents on disk and in TextEdit · \(draft.url.lastPathComponent)"
        } else {
            evidence = "Verified disk contents, URL delivery and TextEdit foreground · \(draft.url.lastPathComponent). Editor focus and contents unconfirmed without Accessibility."
        }
        return true
    }

    /// Only the exact bytes delivered by this session may be used by a later
    /// export. An edit or replacement invalidates the handoff.
    public func verifiedText() async throws -> String {
        guard try await verified(), let draft, draft.matches() else { throw DraftError.changed }
        return String(decoding: draft.bytes, as: UTF8.self)
    }

    /// A definite mismatch is terminal; app delivery is not permission to
    /// retry a write or to export text from a now-different editor buffer.
    func acceptReadback(_ result: DraftEditorReadback) throws -> Bool {
        guard !readbackMismatch else { throw DraftError.editorContentChanged }
        switch result {
        case .matches: return true
        case .unavailable:
            evidence = "Could not verify the focused TextEdit draft."
            return false
        case .mismatch:
            readbackMismatch = true
            evidence = "TextEdit does not show the exact saved draft."
            throw DraftError.editorContentChanged
        }
    }
}
