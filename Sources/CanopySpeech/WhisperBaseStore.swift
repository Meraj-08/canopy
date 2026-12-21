import CryptoKit
import Darwin
import Foundation

public enum WhisperBaseProgress: Equatable, Sendable {
    case downloading(bytes: Int64, total: Int64)
    case verifying
    case testingModel
    case ready
}

public enum WhisperBaseError: LocalizedError, Equatable, Sendable {
    case missingModel, missingHelper, missingFixture, incompatibleHelper, busy, unsafePath
    case insufficientSpace, invalidResponse, incompleteDownload, integrity, selfTest
    case fileOperation(Int32)

    public var errorDescription: String? {
        switch self {
        case .missingModel: "Whisper Base is missing."
        case .missingHelper: "The bundled Whisper helper is missing."
        case .missingFixture: "The bundled Whisper test audio is missing."
        case .incompatibleHelper: "The bundled Whisper helper is incompatible."
        case .busy: "Whisper Base is in use or another model operation is running."
        case .unsafePath: "The Whisper model store contains an unsafe path or file."
        case .insufficientSpace: "There is insufficient space for Whisper Base."
        case .invalidResponse: "The Whisper download server returned an invalid response."
        case .incompleteDownload: "The Whisper download was interrupted. Try again."
        case .integrity: "Whisper Base did not match the pinned model."
        case .selfTest: "Whisper Base failed the offline speech test."
        case .fileOperation(let code): "The Whisper model store could not complete a file operation (\(code))."
        }
    }
}

struct WhisperBasePin: Sendable {
    static let base = Self(
        revision: "5359861c739e955e79d9a303bcbc70fb988958b1",
        byteCount: 147_951_465,
        sha256: "60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe"
    )

    static let id = "whisper-base"
    static let filename = "ggml-base.bin"
    static let engine = "whisper-cli"
    static let format = "GGML"
    static let languages = ["en", "hi", "auto"]
    static let license = "MIT"

    let revision: String
    let byteCount: Int64
    let sha256: String

    var source: URL {
        URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/\(revision)/\(Self.filename)")!
    }

    var partialName: String { ".base-\(revision)-\(sha256).partial" }
}

/// Retain the lease while selected or in use, including until Brain has finished with the model.
public final class WhisperBaseLease: Sendable {
    public let url: URL
    public let id = WhisperBasePin.id
    public let revision: String
    public let sha256: String
    public let byteCount: Int64
    public let verifiedAt: Date

    private let directory: ModelDirectory
    private let fingerprint: ModelFingerprint

    /// A cheap check before capture. A stale lease must be discarded and verified again.
    public var isCurrent: Bool {
        var info = stat()
        return lstat(url.path, &info) == 0 && fingerprint.matches(info)
    }

    fileprivate init(directory: ModelDirectory, pin: WhisperBasePin, fingerprint: ModelFingerprint) {
        self.directory = directory
        self.fingerprint = fingerprint
        url = directory.url.appendingPathComponent(WhisperBasePin.filename)
        revision = pin.revision
        sha256 = pin.sha256
        byteCount = pin.byteCount
        verifiedAt = Date()
    }
}

/// One explicitly initiated job per artifact. The caller owns selection, route acknowledgement
/// and microphone consent. Closing a chooser need not cancel the job.
public actor WhisperBaseStore {
    private let home: URL
    private let pin: WhisperBasePin
    private let transport: any WhisperDownloadTransport
    private let selfTest: any WhisperModelSelfTest
    private var job: Task<WhisperBaseLease, Error>?

    public init() {
        home = FileManager.default.homeDirectoryForCurrentUser
        pin = .base
        transport = WhisperHTTPSDownload()
        selfTest = BundledWhisperSelfTest()
    }

    init(home: URL, pin: WhisperBasePin, transport: any WhisperDownloadTransport, selfTest: any WhisperModelSelfTest) {
        self.home = home
        self.pin = pin
        self.transport = transport
        self.selfTest = selfTest
    }

    public func prepare(
        allowDownload: Bool = true,
        progress: @escaping @Sendable (WhisperBaseProgress) -> Void = { _ in }
    ) async throws -> WhisperBaseLease {
        guard job == nil else { throw WhisperBaseError.busy }
        try Task.checkCancellation()
        let task = Task.detached { [home, pin, transport, selfTest] in
            try await selfTest.preflight()
            let lease: WhisperBaseLease
            do {
                let directory = try ModelDirectory(home: home, create: false, exclusive: false)
                let model = try directory.open(WhisperBasePin.filename)
                progress(.verifying)
                try model.verify(pin)
                progress(.testingModel)
                try await selfTest.run(model: directory.path(of: model))
                lease = try directory.lease(for: model, pin: pin)
            } catch WhisperBaseError.missingModel {
                guard allowDownload else { throw WhisperBaseError.missingModel }
                let directory = try ModelDirectory(home: home, create: true, exclusive: true)
                // An offline import may have won the lock before us.
                if let model = try directory.openIfPresent(WhisperBasePin.filename) {
                    progress(.verifying)
                    try model.verify(pin)
                    progress(.testingModel)
                    try await selfTest.run(model: directory.path(of: model))
                    try directory.readLock()
                    lease = try directory.lease(for: model, pin: pin)
                } else {
                    let fingerprint = try await WhisperDownload(transport: transport, pin: pin)
                        .install(in: directory, selfTest: selfTest, progress: progress)
                    lease = WhisperBaseLease(directory: directory, pin: pin, fingerprint: fingerprint)
                }
            }
            try Task.checkCancellation()
            guard lease.isCurrent else { throw WhisperBaseError.unsafePath }
            progress(.ready)
            return lease
        }
        job = task
        defer { job = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    public func cancelDownload() {
        job?.cancel()
    }

    /// Verify an existing managed copy, including offline imports, without initiating a download.
    public func installed() async throws -> WhisperBaseLease {
        try await Task.detached { [home, pin] in
            let directory = try ModelDirectory(home: home, create: false, exclusive: false)
            let model = try directory.open(WhisperBasePin.filename)
            try model.verify(pin)
            return try directory.lease(for: model, pin: pin)
        }.value
    }

    /// Switch away and release all use leases before removing a model.
    public func remove() async throws {
        guard job == nil else { throw WhisperBaseError.busy }
        try await Task.detached { [home, pin] in
            let directory = try ModelDirectory(home: home, create: false, exclusive: true)
            let model = try directory.open(WhisperBasePin.filename)
            try model.verify(pin)
            try model.checkVerified()
            try directory.unlink(model)
        }.value
    }
}

final class ModelDirectory: Sendable {
    let fd: Int32
    let url: URL

    init(home: URL, create: Bool, exclusive: Bool) throws {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var current = Darwin.open(home.path, flags)
        guard current >= 0 else { throw Self.pathError() }
        defer { if current >= 0 { close(current) } }
        var path = home
        for part in ["Library", "Application Support", "Canopy", "SpeechModels"] {
            if create, mkdirat(current, part, 0o700) != 0, errno != EEXIST {
                throw WhisperBaseError.fileOperation(errno)
            }
            let next = openat(current, part, flags)
            guard next >= 0 else { throw Self.pathError() }
            close(current)
            current = next
            path.appendPathComponent(part)
            let info = try ModelFile.stat(current)
            let forbidden: mode_t = part == "SpeechModels" ? 0o077 : 0o022
            guard info.st_uid == getuid(), info.st_mode & forbidden == 0 else {
                throw WhisperBaseError.unsafePath
            }
        }
        try Self.lock(current, exclusive ? LOCK_EX : LOCK_SH)
        fd = current
        url = path
        current = -1
    }

    deinit { close(fd) }

    private static func pathError() -> WhisperBaseError {
        switch errno {
        case ENOENT: .missingModel
        case ELOOP, ENOTDIR: .unsafePath
        default: .fileOperation(errno)
        }
    }

    private static func lock(_ fd: Int32, _ kind: Int32) throws {
        guard flock(fd, kind | LOCK_NB) == 0 else {
            throw errno == EWOULDBLOCK ? WhisperBaseError.busy : WhisperBaseError.fileOperation(errno)
        }
    }

    func readLock() throws { try Self.lock(fd, LOCK_SH) }

    func open(_ name: String, flags: Int32 = O_RDONLY) throws -> ModelFile {
        let file = openat(fd, name, flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard file >= 0 else { throw Self.pathError() }
        return try ModelFile(fd: file, name: name)
    }

    func openIfPresent(_ name: String, flags: Int32 = O_RDONLY) throws -> ModelFile? {
        do { return try open(name, flags: flags) }
        catch WhisperBaseError.missingModel { return nil }
    }

    func check(_ file: ModelFile, name: String? = nil) throws {
        var current = stat()
        guard fstatat(fd, name ?? file.name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              ModelFile.safe(current),
              file.identity.matches(current) else { throw WhisperBaseError.unsafePath }
    }

    @discardableResult
    func path(of file: ModelFile) throws -> URL {
        try file.checkVerified()
        try check(file)
        var info = stat()
        let path = url.appendingPathComponent(file.name)
        guard lstat(path.path, &info) == 0, file.identity.matches(info) else {
            throw WhisperBaseError.unsafePath
        }
        return path
    }

    func unlink(_ file: ModelFile) throws {
        try check(file)
        guard unlinkat(fd, file.name, 0) == 0 else { throw WhisperBaseError.fileOperation(errno) }
    }

    func lease(for file: ModelFile, pin: WhisperBasePin) throws -> WhisperBaseLease {
        try path(of: file)
        let lease = try WhisperBaseLease(directory: self, pin: pin, fingerprint: file.checkVerified())
        guard lease.isCurrent else { throw WhisperBaseError.unsafePath }
        return lease
    }

    func publish(_ file: ModelFile, verified: ModelFingerprint) throws -> ModelFingerprint {
        try check(file)
        guard renameatx_np(fd, file.name, fd, WhisperBasePin.filename, UInt32(RENAME_EXCL)) == 0 else {
            throw WhisperBaseError.fileOperation(errno)
        }
        try readLock()
        try check(file, name: WhisperBasePin.filename)
        var published = stat()
        let destination = url.appendingPathComponent(WhisperBasePin.filename)
        guard lstat(destination.path, &published) == 0, verified.matches(published, afterRename: true) else {
            throw WhisperBaseError.unsafePath
        }
        return ModelFingerprint(published)
    }
}

struct ModelIdentity: Sendable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }

    func matches(_ info: stat) -> Bool {
        device == info.st_dev && inode == info.st_ino
    }
}

struct ModelFingerprint: Sendable {
    private let identity: ModelIdentity
    private let size: off_t
    private let change: timespec
    private let modification: timespec

    init(_ info: stat) {
        identity = ModelIdentity(info)
        size = info.st_size
        change = info.st_ctimespec
        modification = info.st_mtimespec
    }

    func matches(_ info: stat, afterRename: Bool = false) -> Bool {
        ModelFile.safe(info) && identity.matches(info) && size == info.st_size &&
            modification.tv_sec == info.st_mtimespec.tv_sec &&
            modification.tv_nsec == info.st_mtimespec.tv_nsec &&
            (afterRename || (change.tv_sec == info.st_ctimespec.tv_sec &&
                             change.tv_nsec == info.st_ctimespec.tv_nsec))
    }
}

final class ModelFile {
    let fd: Int32
    let name: String
    let identity: ModelIdentity
    private var verified: stat?

    init(fd: Int32, name: String) throws {
        do {
            let info = try Self.stat(fd)
            guard Self.safe(info) else { throw WhisperBaseError.unsafePath }
            identity = ModelIdentity(info)
        } catch {
            close(fd)
            throw error
        }
        self.fd = fd
        self.name = name
    }

    deinit { close(fd) }

    static func stat(_ fd: Int32) throws -> Darwin.stat {
        var info = Darwin.stat()
        guard fstat(fd, &info) == 0 else { throw WhisperBaseError.fileOperation(errno) }
        return info
    }

    static func safe(_ info: stat) -> Bool {
        info.st_mode & S_IFMT == S_IFREG && info.st_uid == getuid() &&
            info.st_nlink == 1 && info.st_mode & 0o177 == 0
    }

    func verify(_ pin: WhisperBasePin) throws {
        let before = try Self.stat(fd)
        guard before.st_size == pin.byteCount, lseek(fd, 0, SEEK_SET) == 0 else {
            throw WhisperBaseError.integrity
        }
        var digest = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        var remaining = pin.byteCount
        while remaining > 0 {
            try Task.checkCancellation()
            let count = read(fd, &buffer, min(buffer.count, Int(remaining)))
            guard count > 0 else { throw WhisperBaseError.integrity }
            digest.update(data: buffer.prefix(count))
            remaining -= Int64(count)
        }
        let after = try Self.stat(fd)
        guard before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec, Self.safe(after),
              digest.finalize().map({ String(format: "%02x", $0) }).joined() == pin.sha256 else {
            throw WhisperBaseError.integrity
        }
        verified = after
    }

    @discardableResult
    func checkVerified() throws -> ModelFingerprint {
        guard let verified else { throw WhisperBaseError.integrity }
        let fingerprint = ModelFingerprint(verified)
        guard try fingerprint.matches(Self.stat(fd)) else { throw WhisperBaseError.integrity }
        return fingerprint
    }
}
