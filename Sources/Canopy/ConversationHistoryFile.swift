import Darwin
import Foundation

struct ConversationHistoryFile {
    enum Failure: Error { case invalidFile, fileOperation }

    static let defaultURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/Canopy/Conversations", isDirectory: true)
        .appendingPathComponent("history.json")

    private static let byteLimit = 16 * 1024 * 1024
    let url: URL
    private var directory: URL { url.deletingLastPathComponent() }

    func read() throws -> Data? {
        guard try checkDirectory(create: false) else { return nil }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if descriptor < 0 && errno == ENOENT { return nil }
        guard descriptor >= 0 else { throw Failure.fileOperation }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0,
              info.st_size <= Self.byteLimit else { throw Failure.invalidFile }
        let data = try file.read(upToCount: Self.byteLimit + 1) ?? Data()
        guard data.count <= Self.byteLimit else { throw Failure.invalidFile }
        return data
    }

    func write(_ data: Data) throws {
        guard data.count <= Self.byteLimit, try checkDirectory(create: true) else {
            throw Failure.invalidFile
        }
        var template = directory.appendingPathComponent(".history.XXXXXX").path.utf8CString
        let descriptor = template.withUnsafeMutableBufferPointer { buffer in
            guard let address = buffer.baseAddress else { return -1 as Int32 }
            return mkstemp(address)
        }
        guard descriptor >= 0 else { throw Failure.fileOperation }
        let temporary = String(decoding: template.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self)
        defer { _ = unlink(temporary) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? file.close() }
        try file.write(contentsOf: data)
        try file.synchronize()
        try file.close()
        guard rename(temporary, url.path) == 0 else { throw Failure.fileOperation }
    }

    func remove() throws {
        guard try checkDirectory(create: false) else { return }
        // A process killed during an atomic write may leave a private staging file.
        let entries = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        for entry in entries where entry.hasPrefix(".history.") && entry.utf8.count == 15 {
            let path = directory.appendingPathComponent(entry).path
            guard unlink(path) == 0 || errno == ENOENT else { throw Failure.fileOperation }
        }
        guard unlink(url.path) == 0 || errno == ENOENT else { throw Failure.fileOperation }
    }

    private func checkDirectory(create: Bool) throws -> Bool {
        if create {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        var info = stat()
        if lstat(directory.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw Failure.fileOperation
        }
        guard info.st_mode & S_IFMT == S_IFDIR,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            throw Failure.invalidFile
        }
        return true
    }
}
