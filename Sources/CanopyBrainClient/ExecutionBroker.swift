import CryptoKit
import Darwin
import Foundation

/// The lock lives as long as the owner. Only the in-memory grant can spend
/// an occurrence. A receipt (including one loaded after a crash) never can.
@MainActor
public final class ExecutionBroker {
    public enum Failure: Error { case busy, unavailable, conflict, revoked }
    public enum State: String, Codable { case admitted, dispatching, finished, stopped, unresolved }
    public struct Receipt: Codable, Equatable {
        public let id: UUID
        public fileprivate(set) var state: State
        fileprivate let caller, request, digest: Data
        fileprivate var commands: [Data: Data] = [:]
    }
    public struct Grant: Equatable {
        public let id: UUID
        fileprivate let epoch, nonce: UUID
    }
    public enum Admission { case existing(Receipt), accepted(Grant) }

    public static let directory = URL.applicationSupportDirectory.appending(path: "Canopy/Writer")
    private static var attemptedInitialization = false
    public static let shared: ExecutionBroker? = {
        attemptedInitialization = true
        return try? ExecutionBroker(directory: directory)
    }()

    /// A preflight must not acquire the writer lock or create its journal.
    public static var sharedAvailability: Bool? {
        guard attemptedInitialization else { return nil }
        return shared?.healthy ?? false
    }

    private let lock: FileHandle
    private let journal: URL
    private let key: SymmetricKey
    private let epoch = UUID()
    private var receipts: [UUID: Receipt]
    private var active: Grant?
    private var draining = false
    private var healthy = true

    public init(directory: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        var info = stat()
        guard lstat(directory.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode & S_IFMT == S_IFDIR, info.st_mode & 0o077 == 0 else { throw Failure.unavailable }
        let fd = open(directory.appending(path: "owner.lock").path,
                      O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        lock = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        journal = directory.appending(path: "receipts.json")
        let secret = directory.appending(path: "comparison.key")
        if fm.fileExists(atPath: secret.path) {
            let bytes = try Data(contentsOf: secret)
            guard bytes.count == 32 else { throw Failure.unavailable }
            key = SymmetricKey(data: bytes)
            receipts = try JSONDecoder().decode([UUID: Receipt].self, from: Data(contentsOf: journal))
        } else {
            guard !fm.fileExists(atPath: journal.path) else { throw Failure.unavailable }
            key = SymmetricKey(size: .bits256)
            receipts = [:]
            try key.withUnsafeBytes { try Data($0).write(to: secret, options: .withoutOverwriting) }
            try JSONEncoder().encode(receipts).write(to: journal, options: .atomic)
        }
        for (id, receipt) in receipts where receipt.state == .admitted || receipt.state == .dispatching {
            receipts[id]?.state = .unresolved
        }
    }

    private func fingerprint(_ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
    }

    private func persist() throws {
        do {
            try JSONEncoder().encode(receipts).write(to: journal, options: .atomic)
            let file = try FileHandle(forWritingTo: journal)
            defer { try? file.close() }
            try file.synchronize()
        } catch {
            healthy = false
            throw Failure.unavailable
        }
    }

    public func status(caller: String, id: UUID) -> Receipt? {
        guard let receipt = receipts[id], receipt.caller == fingerprint(Data(caller.utf8)) else { return nil }
        return receipt
    }

    public var unresolved: [Receipt] { receipts.values.filter { $0.state == .unresolved } }

    func activeTaskID(caller: String) -> UUID? {
        guard let active else { return nil }
        return status(caller: caller, id: active.id)?.id
    }

    func goalAdmissionStatus(available: Bool) -> String {
        guard healthy else { return "unavailable" }
        return active == nil && available ? "available" : "busy"
    }

    public func admit(caller: String, request: String, body: String, available: Bool = true) throws -> Admission {
        let client = fingerprint(Data(caller.utf8)), requestID = fingerprint(Data(request.utf8))
        let digest = fingerprint(Data(body.utf8))
        if let prior = receipts.values.first(where: { $0.caller == client && $0.request == requestID }) {
            guard prior.digest == digest else { throw Failure.conflict }
            return .existing(prior)
        }
        guard healthy else { throw Failure.unavailable }
        guard active == nil, available else { throw Failure.busy }
        let grant = Grant(id: UUID(), epoch: epoch, nonce: UUID())
        receipts[grant.id] = Receipt(id: grant.id, state: .admitted, caller: client, request: requestID, digest: digest)
        do { try persist() }
        catch { receipts[grant.id] = nil; throw error }
        active = grant
        return .accepted(grant)
    }

    public static func local(_ body: String) throws -> Grant {
        guard let shared, case .accepted(let grant) = try shared.admit(
            caller: "local", request: UUID().uuidString, body: body
        ) else { throw Failure.unavailable }
        return grant
    }

    /// Commit the spent command and in-flight state together before calling the adapter.
    public func consume(_ grant: Grant, command: String, body: Data) throws {
        guard healthy, active == grant, !draining, var receipt = receipts[grant.id],
              receipt.state == .admitted else { throw Failure.revoked }
        let id = fingerprint(Data(command.utf8)), digest = fingerprint(body)
        if let old = receipt.commands[id] { throw old == digest ? Failure.revoked : Failure.conflict }
        // A new transport ID cannot turn the same effect into fresh intent.
        guard !receipt.commands.values.contains(digest) else { throw Failure.revoked }
        receipt.commands[id] = digest
        receipt.state = .dispatching
        receipts[grant.id] = receipt
        do { try persist() }
        catch { receipts[grant.id]?.state = .unresolved; throw error }
    }

    /// A native refusal leaves the goal available for a fresh command.
    /// The refused command and its digest remain spent.
    func returned(_ grant: Grant, result: DesktopResult) {
        returned(grant, verified: result.verified || result.dispatchCertainty == .notSent)
    }

    public func returned(_ grant: Grant, verified: Bool) {
        guard active == grant, receipts[grant.id]?.state == .dispatching else { return }
        receipts[grant.id]?.state = verified && !draining ? .admitted : .unresolved
        if draining { active = nil; draining = false }
        try? persist()
    }

    public func finish(_ grant: Grant, stopped: Bool = false, uncertain: Bool = false) {
        guard active == grant else { return }
        if receipts[grant.id]?.state == .dispatching && healthy {
            draining = true
            return
        }
        if receipts[grant.id]?.state == .admitted {
            receipts[grant.id]?.state = uncertain ? .unresolved : (stopped ? .stopped : .finished)
        }
        active = nil
        try? persist()
    }
}
