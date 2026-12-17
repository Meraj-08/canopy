import Darwin
import Foundation

@MainActor
public final class ReceiptArchive {
    public enum Failure: LocalizedError, Equatable {
        case unavailable, busy, corrupt

        public var errorDescription: String? {
            switch self {
            case .unavailable: "Private run history storage is unavailable."
            case .busy: "Another Canopy process is updating run history. Try again."
            case .corrupt: "Run history could not be validated. The original file is unchanged."
            }
        }
    }

    private struct Snapshot: Codable {
        let version: Int
        let receipts: [RunReceipt]
    }

    public static let limit = 20
    private static let file = "receipts.json"
    private static let maxBytes = 1_048_576
    private let root: URL?
    private let components: [String]

    public init() {
        root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        components = ["Canopy", "RunHistory"]
    }

    /// The specified directory is private to this library. Its parent must exist.
    public init(directory: URL) {
        root = directory.isFileURL ? directory.deletingLastPathComponent() : nil
        components = [directory.lastPathComponent]
    }

    public func list() throws -> [RunReceipt] {
        try access(.read) { $0 }
    }

    /// The caller enables persistence explicitly. This API stores only fields
    /// from RunReceipt. Commands, excerpts and application names are excluded.
    public func append(_ receipt: RunReceipt) throws {
        try Self.validate(receipt)
        try access(.write) { items in
            items.removeAll { $0.id == receipt.id }
            items.insert(receipt, at: 0)
            items = Array(items.prefix(Self.limit))
        }
    }

    public func clear() throws {
        try access(.clear) { _ in () }
    }

    private static func validate(_ receipt: RunReceipt) throws {
        guard receipt.version == 1, receipt.actions >= 0, receipt.observations >= 0,
              receipt.timeline.count <= 4096, receipt.timeline.last?.phase == receipt.phase,
              [.complete, .blocked, .stopped, .uncertain].contains(receipt.phase) else {
            throw Failure.corrupt
        }
        var previousTime = 0
        var previousIndex = 0
        for mark in receipt.timeline {
            guard mark.milliseconds >= previousTime, mark.index >= previousIndex,
                  mark.index <= 5 else { throw Failure.corrupt }
            previousTime = mark.milliseconds
            previousIndex = mark.index
        }
    }

    private enum Operation: Equatable { case read, write, clear }

    private func folder(create: Bool) throws -> Int32? {
        guard let root else { throw Failure.unavailable }
        var fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        do {
            for (index, name) in components.enumerated() {
                guard !["", ".", "..", "/"].contains(name), !name.utf8.contains(0) else {
                    throw Failure.unavailable
                }
                if create, mkdirat(fd, name, 0o700) != 0, errno != EEXIST {
                    throw Failure.unavailable
                }
                let next = openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if next < 0 {
                    if !create, errno == ENOENT {
                        Darwin.close(fd)
                        return nil
                    }
                    throw Failure.unavailable
                }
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

    /// Atomic rename allows a read through an already opened descriptor.
    /// All modifications share a non-blocking lock across Canopy processes.
    private func access<T>(_ operation: Operation, _ body: (inout [RunReceipt]) throws -> T) throws -> T {
        var items: [RunReceipt] = []
        guard let dir = try folder(create: operation == .write) else { return try body(&items) }
        defer { Darwin.close(dir) }

        if operation == .read {
            items = try Self.read(dir).0
            return try body(&items)
        }

        let lock = openat(dir, ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(lock) }
        _ = try Self.checkFile(lock)
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }

        if operation == .clear {
            // Allow the explicit clear action to recover from malformed data.
            let fd = openat(dir, Self.file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            if fd < 0 {
                guard errno == ENOENT else { throw Failure.unavailable }
            } else {
                defer { Darwin.close(fd) }
                let original = try Self.checkFile(fd)
                guard Self.matches(original, in: dir), unlinkat(dir, Self.file, 0) == 0 else {
                    throw Failure.unavailable
                }
            }
            return try body(&items)
        }

        let snapshot = try Self.read(dir)
        items = snapshot.0
        let result = try body(&items)
        let data = try JSONEncoder().encode(Snapshot(version: 1, receipts: items))
        try Self.replace(data, in: dir, original: snapshot.1)
        return result
    }

    private static func read(_ dir: Int32) throws -> ([RunReceipt], stat?) {
        let fd = openat(dir, file, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return ([], nil) }
            throw Failure.unavailable
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let info = try checkFile(fd)
        guard info.st_size > 0, info.st_size <= maxBytes,
              let data = try handle.read(upToCount: maxBytes + 1), data.count == info.st_size,
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data),
              snapshot.version == 1, snapshot.receipts.count <= Self.limit else { throw Failure.corrupt }
        var ids = Set<UUID>()
        for item in snapshot.receipts {
            guard ids.insert(item.id).inserted else { throw Failure.corrupt }
            do { try validate(item) } catch { throw Failure.corrupt }
        }
        return (snapshot.receipts, info)
    }

    private static func replace(_ data: Data, in dir: Int32, original: stat?) throws {
        guard data.count <= maxBytes else { throw Failure.unavailable }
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
            guard matches(original, in: dir),
                  renameat(dir, tmp, dir, file) == 0 else { throw Failure.unavailable }
        } else {
            guard renameatx_np(dir, tmp, dir, file, UInt32(RENAME_EXCL)) == 0 else { throw Failure.unavailable }
        }
    }

    private static func matches(_ original: stat, in dir: Int32) -> Bool {
        var current = stat()
        return fstatat(dir, file, &current, AT_SYMLINK_NOFOLLOW) == 0
            && current.st_dev == original.st_dev
            && current.st_ino == original.st_ino
            && current.st_size == original.st_size
    }

}
