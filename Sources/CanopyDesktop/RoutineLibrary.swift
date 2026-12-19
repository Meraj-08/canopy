import Darwin
import Foundation

/// Source is always loaded for review. Never persist an execution cursor, app
/// reference from a prior run, receipt, or live web evidence.
public struct Routine: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let name: String
    public let source: String

    /// Keep the original spelling, separators and literal data. Never infer
    /// missing context, substitute parameters or reconstruct text from summaries.
    public var reviewGoal: String? {
        guard source.utf8.count <= 8192,
              !source.contains("{{"), !source.contains("}}"),
              (try? WorkflowPlan.parse(source)) != nil else { return nil }
        return source
    }
}

@MainActor
public final class RoutineLibrary {
    public enum Failure: LocalizedError, Equatable {
        case invalidName, emptyPrompt, duplicate, full, tooLong, missing, unavailable, busy, corrupt

        public var errorDescription: String? {
            switch self {
            case .invalidName: "Choose a name with 1 to 60 visible characters."
            case .emptyPrompt: "Enter a goal before saving."
            case .duplicate: "That name already exists. Choose a different name."
            case .full: "The library holds 40 entries. Remove one before saving."
            case .tooLong: "Saved entries must fit in 8 KB."
            case .missing: "That entry has already been removed."
            case .unavailable: "Could not access private storage. Check folder permissions."
            case .busy: "Another Canopy window is updating this library. Try again."
            case .corrupt: "Saved entries could not be validated. The original file is unchanged."
            }
        }
    }

    private struct Snapshot: Codable {
        let version: Int
        let routines: [Routine]
    }

    public enum Storage { case routines, prompts }

    public enum Review {
        case items([Routine])
        case original(Data)
    }

    private let storage: Storage
    private var file: String { storage == .prompts ? "prompts.json" : "routines.json" }
    private static let maxBytes = 1_048_576
    private let root: URL?
    private let components: [String]

    public init(storage: Storage = .routines) {
        self.storage = storage
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        components = ["Canopy", storage == .prompts ? "Prompts" : "Routines"]
    }

    /// The specified directory is private to this library. Its parent must exist.
    public init(directory: URL, storage: Storage = .routines) {
        self.storage = storage
        root = directory.isFileURL ? directory.deletingLastPathComponent() : nil
        components = [directory.lastPathComponent]
    }

    /// Unlike list(), this never requires an obsolete command to compile.
    /// Preserve unknown versions or fields byte-for-byte for manual export.
    public func review() throws -> Review {
        try locked { dir in
            guard let (data, _) = try read(dir) else { return .items([]) }
            guard let items = try? decode(data),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(json.keys) == ["version", "routines"],
                  let rows = json["routines"] as? [[String: Any]],
                  rows.allSatisfy({ Set($0.keys) == ["id", "name", "source"] })
            else { return .original(data) }
            return .items(items)
        }
    }

    public func list() throws -> [Routine] {
        try access(writing: false) { $0 }
    }

    @discardableResult
    public func save(name: String, source: String) throws -> Routine {
        let item = Routine(id: UUID(), name: try Self.normalized(name), source: source)
        try validate(item)
        return try access(writing: true) { items in
            guard !items.contains(where: { Self.key($0.name) == Self.key(item.name) }) else {
                throw Failure.duplicate
            }
            guard items.count < 40 else { throw Failure.full }
            items.insert(item, at: 0)
            return item
        }
    }

    public func remove(id: UUID) throws {
        try access(writing: true) { items in
            guard let index = items.firstIndex(where: { $0.id == id }) else { throw Failure.missing }
            items.remove(at: index)
        }
    }

    private static func normalized(_ name: String) throws -> String {
        let result = name.trimmingCharacters(in: .whitespaces)
        guard !result.isEmpty, result.count <= 60, result.utf8.count <= 256,
              name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
        else { throw Failure.invalidName }
        return result
    }

    private static func key(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private func validate(_ item: Routine) throws {
        guard try Self.normalized(item.name) == item.name else { throw Failure.invalidName }
        guard item.source.utf8.count <= 8192 else { throw Failure.tooLong }
        switch storage {
        case .routines:
            _ = try WorkflowPlan.parse(item.source, previous: nil)
        case .prompts:
            guard !item.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw Failure.emptyPrompt }
        }
    }

    private func folder() throws -> Int32 {
        guard let root else { throw Failure.unavailable }
        var fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        do {
            for (index, name) in components.enumerated() {
                guard !["", ".", "..", "/"].contains(name), !name.utf8.contains(0),
                      mkdirat(fd, name, 0o700) == 0 || errno == EEXIST else { throw Failure.unavailable }
                let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw Failure.unavailable }
                Darwin.close(fd)
                fd = next
                var info = stat()
                let mask: mode_t = index == components.count - 1 ? 0o077 : 0o022
                guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & mask == 0
                else { throw Failure.unavailable }
            }
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    private static func checkFile(_ fd: Int32) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_uid == geteuid(), info.st_mode & 0o077 == 0
        else { throw Failure.unavailable }
        return info
    }

    /// One short transaction reads the latest snapshot under a non-blocking
    /// process lock. The lock file stays in place when the snapshot is replaced.
    private func locked<T>(_ body: (Int32) throws -> T) throws -> T {
        let dir = try folder()
        defer { Darwin.close(dir) }
        let lock = openat(dir, ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(lock) }
        _ = try Self.checkFile(lock)
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        return try body(dir)
    }

    private func access<T>(writing: Bool, _ body: (inout [Routine]) throws -> T) throws -> T {
        try locked { dir in
            let original = try read(dir)
            var items = try original.map { try decode($0.0) } ?? []
            for item in items {
                do { try validate(item) } catch { throw Failure.corrupt }
            }
            let result = try body(&items)
            if writing {
                let snapshot = Snapshot(version: 1, routines: items)
                try replace(try JSONEncoder().encode(snapshot), in: dir, original: original?.1)
            }
            return result
        }
    }

    private func read(_ dir: Int32) throws -> (Data, stat)? {
        let fd = openat(dir, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let info = try Self.checkFile(fd)
        guard info.st_size <= Self.maxBytes else { throw Failure.corrupt }
        if info.st_size == 0 { return (Data(), info) }
        guard let data = try handle.read(upToCount: Self.maxBytes + 1), data.count == info.st_size
        else { throw Failure.corrupt }
        return (data, info)
    }

    private func decode(_ data: Data) throws -> [Routine] {
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.version == 1, snapshot.routines.count <= 40 else { throw Failure.corrupt }
        var ids = Set<UUID>()
        var names = Set<String>()
        for item in snapshot.routines {
            guard ids.insert(item.id).inserted, names.insert(Self.key(item.name)).inserted,
                  (try? Self.normalized(item.name)) == item.name else { throw Failure.corrupt }
        }
        return snapshot.routines
    }

    private func replace(_ data: Data, in dir: Int32, original: stat?) throws {
        guard data.count <= Self.maxBytes else { throw Failure.full }
        let tmp = ".pending-" + UUID().uuidString
        let fd = openat(dir, tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            unlinkat(dir, tmp, 0)
        }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        if let original {
            var current = stat()
            guard fstatat(dir, file, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_dev == original.st_dev, current.st_ino == original.st_ino,
                  current.st_size == original.st_size,
                  renameat(dir, tmp, dir, file) == 0 else { throw Failure.unavailable }
        } else {
            guard renameatx_np(dir, tmp, dir, file, UInt32(RENAME_EXCL)) == 0 else { throw Failure.unavailable }
        }
    }
}
