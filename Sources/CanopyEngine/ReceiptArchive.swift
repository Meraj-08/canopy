import CryptoKit
import Darwin
import Foundation

@MainActor
public final class ReceiptArchive {
    public enum Failure: LocalizedError, Equatable {
        case unavailable, busy, corrupt, notFound

        public var errorDescription: String? {
            switch self {
            case .unavailable: "Private run history storage is unavailable."
            case .busy: "Another Canopy process is updating run history. Try again."
            case .corrupt: "Run history could not be validated. The original file is unchanged."
            case .notFound: "No matching unresolved effect."
            }
        }
    }

    public struct HistoryClearReport: Equatable, Sendable {
        public let removedReceipts: Int
        public let preservedUnresolved: Int
        public let preservedEffects: [UnresolvedEffectRecord]
        public let warning: String?

        public init(
            removedReceipts: Int,
            preservedUnresolved: Int,
            preservedEffects: [UnresolvedEffectRecord] = [],
            warning: String?
        ) {
            self.removedReceipts = removedReceipts
            self.preservedUnresolved = preservedUnresolved
            self.preservedEffects = preservedEffects
            self.warning = warning
        }

        public static func warning(for count: Int) -> String {
            let noun = count == 1 ? "effect" : "effects"
            return "\(count) unresolved \(noun) kept until acknowledged."
        }
    }

    private struct SnapshotProbe: Decodable {
        let version: Int?
        let receipts: [RunReceipt]?
        let unresolved: [UnresolvedEffectRecord]?
    }

    private struct Envelope: Codable {
        var schema: Int
        var kind: String
        var receipt: RunReceipt?
        var effect: UnresolvedEffectRecord?
    }

    private struct Loaded {
        var receipts: [RunReceipt] = []
        var effects: [UnresolvedEffectRecord] = []
        var original: stat?
        var badLines: [String] = []
        var needsRewrite = false
    }

    public static let limit = 20
    private static let file = "receipts.json"
    private static let quarantineFile = "receipts.quarantine"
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

    package var directoryURL: URL? { components.reduce(root) { $0?.appendingPathComponent($1) } }

    // A store owns the folder for its lifetime. Independent archive clients in
    // the same app share that lease, but a new store must acquire its own.
    package final class Ownership {
        fileprivate let fd: Int32
        fileprivate init(_ fd: Int32) { self.fd = fd }
        deinit { Darwin.close(fd) }
    }

    // Borrowing a lease must not keep it alive until an autorelease pool drains.
    private struct WeakOwner { weak var value: Ownership? }
    private static var owners: [String: WeakOwner] = [:]

    package func claimOwnership() throws -> Ownership {
        guard let dir = try folder(create: true) else { throw Failure.unavailable }
        defer { Darwin.close(dir) }
        return try Self.ownership(dir, sharing: false)
    }

    private static func ownership(_ dir: Int32, sharing: Bool) throws -> Ownership {
        let fd = openat(dir, ".owner", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        let lease = Ownership(fd)
        let info = try checkFile(fd)
        let key = "\(info.st_dev):\(info.st_ino)"
        if let existing = owners[key]?.value {
            guard sharing else { throw Failure.busy }
            return existing
        }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        owners = owners.filter { $0.value.value != nil }
        owners[key] = WeakOwner(value: lease)
        return lease
    }

    package func withOwnership<T>(_ operation: () throws -> T) throws -> T {
        guard let dir = try folder(create: true) else { throw Failure.unavailable }
        defer { Darwin.close(dir) }
        let lease = try Self.ownership(dir, sharing: true)
        return try withExtendedLifetime(lease) { try operation() }
    }

    public func list() throws -> [RunReceipt] {
        try load().receipts
    }

    public func unresolvedEffects() throws -> [UnresolvedEffectRecord] {
        try load().effects.filter { !$0.reconciled }
    }

    /// The caller enables persistence explicitly. Stored fields are the sanitized
    /// receipt projection. Prompts, secrets and URL queries are not written.
    public func append(_ receipt: RunReceipt) throws {
        let clean = receipt.sanitized()
        try Self.validate(clean)
        try mutate { loaded in
            loaded.receipts.removeAll { $0.id == clean.id }
            loaded.receipts.insert(clean, at: 0)
            loaded.receipts = Array(loaded.receipts.prefix(Self.limit))
        }
    }

    private struct AlreadyStored: Error {}

    /// Adds the receipt only if its ID is not stored, checked under the same lock as the write,
    /// so a receipt another process just saved (with a later cost, say) is never replaced.
    /// Returns false when it was already there.
    public func appendIfAbsent(_ receipt: RunReceipt) throws -> Bool {
        let clean = receipt.sanitized()
        try Self.validate(clean)
        do {
            try mutate { loaded in
                if loaded.receipts.contains(where: { $0.id == clean.id }) { throw AlreadyStored() }
                loaded.receipts.insert(clean, at: 0)
                loaded.receipts = Array(loaded.receipts.prefix(Self.limit))
            }
            return true
        } catch is AlreadyStored {
            return false
        }
    }

    /// Replaces a stored receipt in place under the archive lock, keeping its position.
    /// Throws `notFound` when the ID is missing or `allowed` rejects the stored copy,
    /// and leaves the file untouched on any failure.
    public func replace(_ receipt: RunReceipt, only allowed: (RunReceipt) -> Bool = { _ in true }) throws {
        let clean = receipt.sanitized()
        try Self.validate(clean)
        try mutate { loaded in
            guard let index = loaded.receipts.firstIndex(where: { $0.id == clean.id }),
                  allowed(loaded.receipts[index]) else { throw Failure.notFound }
            loaded.receipts[index] = clean
        }
    }

    public func recordUnresolved(_ record: UnresolvedEffectRecord) throws {
        let clean = record.sanitized()
        guard clean.isStructurallyValid else { throw Failure.corrupt }
        try mutate { loaded in
            loaded.effects.removeAll { $0.effectID == clean.effectID && !$0.reconciled }
            loaded.effects.insert(clean, at: 0)
        }
    }

    /// Marks an open effect resolved. The record stays in the ledger until a clear
    /// that is allowed to remove it. `possibly_sent` is not a reconciliation result.
    public func reconcile(effectID: String, certainty: DispatchCertainty, reason: String) throws {
        guard certainty != .possiblySent, let safeReason = LedgerRedaction.auditOrRedacted(reason),
              LedgerRedaction.acceptsAuditToken(safeReason) else { throw Failure.corrupt }
        var found = false
        try mutate { loaded in
            for index in loaded.effects.indices where loaded.effects[index].effectID == effectID
                && !loaded.effects[index].reconciled {
                found = true
                let current = loaded.effects[index]
                loaded.effects[index] = UnresolvedEffectRecord(
                    schema: current.schema, id: current.id, effectID: current.effectID,
                    attemptID: current.attemptID, receiptID: current.receiptID, certainty: certainty,
                    reason: safeReason, comparison: current.comparison, route: current.route,
                    timing: current.timing, cost: current.cost, reconciled: true
                )
            }
            guard found else { throw Failure.notFound }
        }
    }

    /// What is stored right now, read without touching the file: no quarantine, no rewrite.
    /// `damagedLines` counts entries that could not be read; they are left where they are.
    public struct ReadOnlySnapshot: Equatable, Sendable {
        public let unresolved: [UnresolvedEffectRecord]
        public let damagedLines: Int
        fileprivate let revision: Data
    }

    private static func revision(_ data: Data?) -> Data {
        Data(SHA256.hash(data: data ?? Data()))
    }

    public func readOnlySnapshot() throws -> ReadOnlySnapshot {
        guard let dir = try folder(create: false) else {
            return ReadOnlySnapshot(unresolved: [], damagedLines: 0, revision: Self.revision(nil))
        }
        defer { Darwin.close(dir) }
        let raw = try Self.readRaw(dir)
        let loaded = try raw.map { try Self.interpret($0.data) } ?? Loaded()
        return ReadOnlySnapshot(unresolved: loaded.effects.filter { !$0.reconciled },
                                damagedLines: loaded.badLines.count, revision: Self.revision(raw?.data))
    }

    // The existing private lock inode is never replaced. A nonempty lock holds
    // a versioned intent, three SHA-256 fingerprints and a checksum, never text.
    private static let originalFile = ".clear-original"
    package enum ClearStage { case backedUp, marked, archiveCleared, tasksCleared, restoring, restored, truncating }

    private static func writeIntent(_ kind: String, revisions: Data, to handle: FileHandle) throws {
        let body = Data(kind.utf8) + revisions
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: body + revision(body))
        try handle.synchronize()
    }

    package func clearHistory(matching snapshot: ReadOnlySnapshot, taskRevision: Data,
                              checkpoint: (ClearStage) throws -> Void = { _ in },
                              removingTasks: () throws -> Void) throws -> Int {
        guard taskRevision.count == 32, let dir = try folder(create: true) else { throw Failure.unavailable }
        defer { Darwin.close(dir) }
        return try withHistoryLock(dir) { lock in
            guard try Self.checkFile(lock).st_size == 0 else { throw Failure.busy }
            let raw = try Self.readRaw(dir)
            guard Self.revision(raw?.data) == snapshot.revision else { throw Failure.busy }
            // An empty marker under this lock means no clear or undo needs the backup.
            // A previous attempt may have stopped before writing the first intent byte.
            try Self.discardOriginal(dir)
            guard let raw else {
                try removingTasks()
                return 0
            }
            let loaded = try Self.interpret(raw.data)
            guard loaded.badLines.isEmpty else { throw Failure.corrupt }
            let kept = Loaded(effects: loaded.effects.filter { !$0.reconciled }, original: raw.info)
            let revisions = taskRevision + snapshot.revision + Self.revision(try Self.encodeLines(kept))
            let handle = FileHandle(fileDescriptor: lock, closeOnDealloc: false)
            try Self.replace(raw.data, in: dir, original: nil, name: Self.originalFile)
            try checkpoint(.backedUp)
            try Self.writeIntent("CH01", revisions: revisions, to: handle)
            try checkpoint(.marked)
            do { try Self.commit(kept, in: dir, force: true) }
            catch {
                try Self.writeIntent("UNDO", revisions: revisions, to: handle)
                try Self.finishClear(handle, dir)
                throw error
            }
            try checkpoint(.archiveCleared)
            do { try removingTasks() }
            catch {
                try Self.writeIntent("UNDO", revisions: revisions, to: handle)
                try checkpoint(.restoring)
                let current = try Self.readRaw(dir)
                guard Self.revision(current?.data) == revisions.suffix(32) else { throw Failure.busy }
                try Self.replace(raw.data, in: dir, original: current?.info)
                try checkpoint(.restored)
                try checkpoint(.truncating)
                try Self.finishClear(handle, dir)
                throw error
            }
            try checkpoint(.tasksCleared)
            try Self.finishClear(handle, dir)
            return kept.effects.count
        }
    }

    @discardableResult
    private static func discardOriginal(_ dir: Int32) throws -> Int {
        if unlinkat(dir, originalFile, 0) == 0 { return 1 }
        guard errno == ENOENT else { throw Failure.unavailable }
        return 0
    }

    private static func finishClear(_ handle: FileHandle, _ dir: Int32) throws {
        try handle.truncate(atOffset: 0)
        try handle.synchronize()
        try discardOriginal(dir)
    }

    package func hasPendingClear() throws -> Bool {
        guard let dir = try folder(create: false) else { return false }
        defer { Darwin.close(dir) }
        var info = stat()
        guard fstatat(dir, ".lock", &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return false }
            throw Failure.unavailable
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw Failure.unavailable }
        return info.st_size != 0
    }

    /// Called before the store opens. Ordinary opens do not create a lock or write anything.
    package func recoverHistory(taskRevision: () throws -> Data?, removingTasks: () throws -> Void) throws {
        guard let dir = try folder(create: false) else { return }
        var backup = stat()
        defer { Darwin.close(dir) }
        guard try hasPendingClear() || fstatat(dir, Self.originalFile, &backup, AT_SYMLINK_NOFOLLOW) == 0 else { return }
        try withHistoryLock(dir) { lock in
            let handle = FileHandle(fileDescriptor: lock, closeOnDealloc: false)
            let size = try Self.checkFile(lock).st_size
            guard size != 0 else { try Self.discardOriginal(dir); return }
            guard size == 132, let data = try handle.read(upToCount: 132), data.count == 132,
                  data.prefix(4) == Data("CH01".utf8) || data.prefix(4) == Data("UNDO".utf8),
                  data.suffix(32) == Self.revision(data.prefix(100)) else { throw Failure.corrupt }
            let raw = try Self.readRaw(dir)
            let current = Self.revision(raw?.data)
            guard let backup = try Self.readRaw(dir, name: Self.originalFile),
                  Self.revision(backup.data) == data[36..<68] else { throw Failure.corrupt }
            if data.prefix(4) == Data("UNDO".utf8) {
                guard current == data[36..<68] || current == data[68..<100] else { throw Failure.busy }
                if current != data[36..<68] {
                    try Self.replace(backup.data, in: dir, original: raw?.info)
                }
                try Self.finishClear(handle, dir)
                return
            }
            // Only forward clear can delete tasks. Undo restores receipts alone.
            let tasks = try taskRevision()
            guard tasks == nil || tasks == data[4..<36] else { throw Failure.busy }
            if current == data[36..<68], let raw {
                let loaded = try Self.interpret(raw.data)
                let kept = Loaded(effects: loaded.effects.filter { !$0.reconciled }, original: raw.info)
                guard try Self.revision(Self.encodeLines(kept)) == data[68..<100] else { throw Failure.corrupt }
                try Self.commit(kept, in: dir, force: true)
            } else if current != data[68..<100] {
                throw Failure.busy
            }
            if tasks != nil { try removingTasks() }
            try Self.finishClear(handle, dir)
        }
    }

    private static let previous = "Previous History"
    private static let savedNames = ["history.json", "receipts.json", "original.json", "clear.marker", "unsaved.json"]

    private static func previousDirectory(_ dir: Int32, create: Bool) throws -> Int32? {
        if create, mkdirat(dir, previous, 0o700) != 0, errno != EEXIST { throw Failure.unavailable }
        let fd = openat(dir, previous, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, !create, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            Darwin.close(fd)
            throw Failure.unavailable
        }
        return fd
    }

    /// Keep a conflicting terminal result outside the live history. Explicit
    /// deletion removes these files along with other set-aside results.
    package func preserveUnsavedResults(_ data: Data) throws {
        guard let dir = try folder(create: false) else { throw Failure.unavailable }
        defer { Darwin.close(dir) }
        try withLock(dir) {
            guard let previous = try Self.previousDirectory(dir, create: true) else { throw Failure.unavailable }
            defer { Darwin.close(previous) }
            try Self.replace(data, in: previous, original: nil,
                             name: UUID().uuidString + "-unsaved.json", limit: 16 * Self.maxBytes)
        }
    }

    /// Only after explicit confirmation. Copy every source before changing either
    /// live file. Unreadable bytes remain available in Previous History.
    package func startFresh(tasks: Data?, unsaved: Data? = nil, resetTasks: () throws -> Void) throws {
        guard let dir = try folder(create: false) else { throw Failure.unavailable }
        defer { Darwin.close(dir) }
        try withHistoryLock(dir) { lock in
            let handle = FileHandle(fileDescriptor: lock, closeOnDealloc: false)
            let size = try Self.checkFile(lock).st_size
            guard size > 0, size <= Self.maxBytes, let marker = try handle.read(upToCount: Int(size)),
                  marker.count == size else { throw Failure.corrupt }
            let live = try Self.readRaw(dir, allowEmpty: true)
            let original = try Self.readRaw(dir, name: Self.originalFile, allowEmpty: true)
            guard let previous = try Self.previousDirectory(dir, create: true) else { throw Failure.unavailable }
            defer { Darwin.close(previous) }
            let prefix = UUID().uuidString + "-"
            for (name, data) in zip(Self.savedNames, [tasks, live?.data, original?.data, marker, unsaved]) {
                if let data { try Self.replace(data, in: previous, original: nil, name: prefix + name, limit: 16 * Self.maxBytes) }
            }
            var open: [UnresolvedEffectRecord] = []
            for bytes in [live?.data, original?.data].compactMap({ $0 }) {
                guard let loaded = try? Self.interpret(bytes) else { continue }
                for effect in loaded.effects where !effect.reconciled && !open.contains(effect) {
                    open.append(effect)
                }
            }
            try Self.commit(Loaded(effects: open, original: live?.info), in: dir, force: true)
            try resetTasks()
            try Self.finishClear(handle, dir)
        }
    }

    /// Settings' explicit delete-all action also covers set-aside files. Never
    /// follow a link or remove an unrelated file in the recovery folder.
    package func removePreviousHistory() throws -> Int {
        guard let dir = try folder(create: false) else { return 0 }
        defer { Darwin.close(dir) }
        return try withLock(dir) {
            var count = try Self.discardOriginal(dir)
            guard let previous = try Self.previousDirectory(dir, create: false) else { return count }
            defer { Darwin.close(previous) }
            guard let url = directoryURL?.appendingPathComponent(Self.previous) else { throw Failure.unavailable }
            for name in try FileManager.default.contentsOfDirectory(atPath: url.path) {
                guard name.count > 37, UUID(uuidString: String(name.prefix(36))) != nil,
                      name.dropFirst(36).first == "-", Self.savedNames.contains(String(name.dropFirst(37))) else { continue }
                var info = stat()
                guard fstatat(previous, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                      info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                      unlinkat(previous, name, 0) == 0 else { throw Failure.unavailable }
                count += 1
            }
            if unlinkat(dir, Self.previous, AT_REMOVEDIR) != 0, errno != ENOTEMPTY { throw Failure.unavailable }
            return count
        }
    }

    public func exportJSON() throws -> Data {
        let loaded = try load()
        return LedgerExport.json(receipts: loaded.receipts, effects: loaded.effects)
    }

    public func exportMarkdown() throws -> String {
        let loaded = try load()
        return LedgerExport.markdown(receipts: loaded.receipts, effects: loaded.effects)
    }

    /// Removes saved receipts. Unresolved effects stay, with a warning, until
    /// `acknowledgeUnresolved` is true. A fully unreadable file is quarantined and removed
    /// so a later append can recover; it contains no recoverable effect records.
    @discardableResult
    public func clear(acknowledgeUnresolved: Bool = false) throws -> HistoryClearReport {
        guard let dir = try folder(create: false) else {
            return HistoryClearReport(removedReceipts: 0, preservedUnresolved: 0, warning: nil)
        }
        defer { Darwin.close(dir) }
        return try withLock(dir) {
            let raw: (data: Data, info: stat)
            do {
                guard let read = try Self.readRaw(dir) else {
                    return HistoryClearReport(removedReceipts: 0, preservedUnresolved: 0, warning: nil)
                }
                raw = read
            } catch Failure.corrupt {
                try Self.removeFile(in: dir)
                return HistoryClearReport(removedReceipts: 0, preservedUnresolved: 0, warning: nil)
            }

            let loaded: Loaded
            do {
                var parsed = try Self.interpret(raw.data)
                parsed.original = raw.info
                loaded = parsed
            } catch Failure.corrupt {
                if let text = String(data: raw.data, encoding: .utf8) {
                    try Self.appendQuarantine([text], in: dir)
                }
                try Self.removeFile(in: dir, matching: raw.info)
                return HistoryClearReport(removedReceipts: 0, preservedUnresolved: 0, warning: nil)
            }

            if !loaded.badLines.isEmpty {
                try Self.appendQuarantine(loaded.badLines, in: dir)
            }
            let open = loaded.effects.filter { !$0.reconciled }
            if !open.isEmpty && !acknowledgeUnresolved {
                let kept = Loaded(receipts: [], effects: open, original: raw.info)
                try Self.commit(kept, in: dir, force: true)
                return HistoryClearReport(
                    removedReceipts: loaded.receipts.count, preservedUnresolved: open.count,
                    preservedEffects: open,
                    warning: HistoryClearReport.warning(for: open.count)
                )
            }
            var deleting = loaded
            deleting.receipts = []
            deleting.effects = []
            try Self.commit(deleting, in: dir, force: true)
            return HistoryClearReport(
                removedReceipts: loaded.receipts.count, preservedUnresolved: 0,
                preservedEffects: [], warning: nil
            )
        }
    }

    /// Removes only open unresolved effects matching `expected` under the archive lock.
    /// Receipts, settled effects, and any other open effects (including those sharing `id`) remain untouched.
    @discardableResult
    public func removeUnresolved(matching expected: [UnresolvedEffectRecord]) throws -> Int {
        guard !expected.isEmpty else { return 0 }
        var removed = 0
        try mutate { loaded in
            var remaining = expected
            var count = 0
            loaded.effects.removeAll { effect in
                guard !effect.reconciled, let index = remaining.firstIndex(of: effect) else {
                    return false
                }
                remaining.remove(at: index)
                count += 1
                return true
            }
            removed = count
        }
        return removed
    }

    private static func validate(_ receipt: RunReceipt) throws {
        guard ReceiptSchema.accepts(receipt.version), receipt.actions >= 0, receipt.observations >= 0,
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
        let derived = RunReceipt.deriveCertainty(actions: receipt.actions, phase: receipt.phase,
                                                 timeline: receipt.timeline)
        if receipt.version >= ReceiptSchema.current {
            guard receipt.dispatchCertainty == derived else { throw Failure.corrupt }
        } else if let certainty = receipt.dispatchCertainty, certainty != derived {
            throw Failure.corrupt
        }
        for identifier in [receipt.effectID, receipt.attemptID, receipt.observationID] {
            if let identifier, !OpaqueID.valid(identifier) { throw Failure.corrupt }
        }
        if let comparison = receipt.comparison, !comparison.isValid { throw Failure.corrupt }
        if let route = receipt.route, !route.isValid { throw Failure.corrupt }
        if let timing = receipt.timing, !timing.isValid { throw Failure.corrupt }
        if let cost = receipt.cost, !cost.isValid { throw Failure.corrupt }
        if let reason = receipt.reason, !LedgerRedaction.acceptsAuditToken(reason) { throw Failure.corrupt }
    }

    private func load() throws -> Loaded {
        guard let dir = try folder(create: false) else { return Loaded() }
        defer { Darwin.close(dir) }
        let loaded = try Self.readLoaded(dir)
        guard loaded.needsRewrite || !loaded.badLines.isEmpty else { return loaded }
        do {
            return try withLock(dir) {
                let fresh = try Self.readLoaded(dir)
                if !fresh.badLines.isEmpty {
                    try Self.appendQuarantine(fresh.badLines, in: dir)
                }
                if fresh.needsRewrite || !fresh.badLines.isEmpty {
                    try Self.commit(fresh, in: dir, force: false)
                }
                return fresh
            }
        } catch Failure.busy {
            return loaded
        }
    }

    private func mutate(_ change: (inout Loaded) throws -> Void) throws {
        guard let dir = try folder(create: true) else { throw Failure.unavailable }
        defer { Darwin.close(dir) }
        try withLock(dir) {
            var loaded = try Self.readLoaded(dir)
            if !loaded.badLines.isEmpty {
                try Self.appendQuarantine(loaded.badLines, in: dir)
            }
            try change(&loaded)
            try Self.commit(loaded, in: dir, force: true)
        }
    }

    private static func readLoaded(_ dir: Int32) throws -> Loaded {
        guard let raw = try readRaw(dir) else { return Loaded() }
        var loaded = try interpret(raw.data)
        loaded.original = raw.info
        return loaded
    }

    private static func commit(_ loaded: Loaded, in dir: Int32, force: Bool) throws {
        let empty = loaded.receipts.isEmpty && loaded.effects.isEmpty
        if empty {
            if loaded.original != nil {
                try removeFile(in: dir, matching: loaded.original)
            }
            return
        }
        guard force || loaded.needsRewrite || !loaded.badLines.isEmpty else { return }
        let data = try encodeLines(loaded)
        try replace(data, in: dir, original: loaded.original)
    }

    private static func encodeLines(_ loaded: Loaded) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = Data()
        for receipt in loaded.receipts {
            let line = try encoder.encode(Envelope(schema: ReceiptSchema.current, kind: "receipt",
                                                   receipt: receipt.sanitized(), effect: nil))
            data.append(line)
            data.append(0x0A)
        }
        for effect in loaded.effects {
            let line = try encoder.encode(Envelope(schema: ReceiptSchema.current, kind: "unresolved",
                                                   receipt: nil, effect: effect.sanitized()))
            data.append(line)
            data.append(0x0A)
        }
        guard data.count <= maxBytes else { throw Failure.unavailable }
        return data
    }

    private static func interpret(_ data: Data) throws -> Loaded {
        let decoder = JSONDecoder()
        if let probe = try? decoder.decode(SnapshotProbe.self, from: data),
           let version = probe.version, let receipts = probe.receipts {
            return try interpretSnapshot(version: version, receipts: receipts, effects: probe.unresolved ?? [])
        }
        return try interpretLines(data, decoder: decoder)
    }

    private static func interpretSnapshot(version: Int, receipts: [RunReceipt],
                                          effects: [UnresolvedEffectRecord]) throws -> Loaded {
        guard ReceiptSchema.accepts(version), receipts.count <= limit else { throw Failure.corrupt }
        var loaded = Loaded()
        var ids = Set<UUID>()
        for item in receipts {
            let safe = item.sanitized()
            guard ids.insert(safe.id).inserted else { throw Failure.corrupt }
            try validate(safe)
            if safe != item { loaded.needsRewrite = true }
            loaded.receipts.append(safe)
        }
        for item in effects {
            let safe = item.sanitized()
            guard safe.isStructurallyValid else { throw Failure.corrupt }
            if safe != item { loaded.needsRewrite = true }
            loaded.effects.append(safe)
        }
        return loaded
    }

    /// Valid lines are kept. A truncated or corrupt line is returned separately so the
    /// caller can quarantine it without dropping prior receipts or unresolved effects.
    private static func interpretLines(_ data: Data, decoder: JSONDecoder) throws -> Loaded {
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.corrupt }
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.last?.isEmpty == true { lines.removeLast() }
        var loaded = Loaded()
        var ids = Set<UUID>()
        var openEffectIDs = Set<String>()
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            guard let envelope = try? decoder.decode(Envelope.self, from: Data(trimmed.utf8)),
                  envelope.schema == ReceiptSchema.current else {
                loaded.badLines.append(line)
                continue
            }
            switch envelope.kind {
            case "receipt":
                guard loaded.receipts.count < limit, let receipt = envelope.receipt else {
                    loaded.badLines.append(line)
                    continue
                }
                let safe = receipt.sanitized()
                do {
                    guard ids.insert(safe.id).inserted else { throw Failure.corrupt }
                    try validate(safe)
                } catch {
                    ids.remove(safe.id)
                    loaded.badLines.append(line)
                    continue
                }
                if safe != receipt { loaded.needsRewrite = true }
                loaded.receipts.append(safe)
            case "unresolved":
                guard let effect = envelope.effect else {
                    loaded.badLines.append(line)
                    continue
                }
                let safe = effect.sanitized()
                guard safe.isStructurallyValid else {
                    loaded.badLines.append(line)
                    continue
                }
                if !safe.reconciled && !openEffectIDs.insert(safe.effectID).inserted {
                    loaded.badLines.append(line)
                    continue
                }
                if safe != effect { loaded.needsRewrite = true }
                loaded.effects.append(safe)
            default:
                loaded.badLines.append(line)
            }
        }
        let meaningful = text.contains { !$0.isWhitespace }
        if loaded.receipts.isEmpty && loaded.effects.isEmpty && (meaningful || !loaded.badLines.isEmpty) {
            throw Failure.corrupt
        }
        return loaded
    }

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

    private func withLock<T>(_ dir: Int32, _ body: () throws -> T) throws -> T {
        try withHistoryLock(dir) { lock in
            guard try Self.checkFile(lock).st_size == 0 else { throw Failure.busy }
            return try body()
        }
    }

    private func withHistoryLock<T>(_ dir: Int32, _ body: (Int32) throws -> T) throws -> T {
        let lease = try Self.ownership(dir, sharing: true)
        defer { withExtendedLifetime(lease) {} }
        let lock = openat(dir, ".lock", O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard lock >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(lock) }
        _ = try Self.checkFile(lock)
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        return try body(lock)
    }

    private static func readRaw(_ dir: Int32, name: String = file, allowEmpty: Bool = false) throws -> (data: Data, info: stat)? {
        let fd = openat(dir, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        let info = try checkFile(fd)
        if allowEmpty && info.st_size == 0 { return (Data(), info) }
        guard info.st_size > 0, info.st_size <= maxBytes,
              let data = try handle.read(upToCount: maxBytes + 1), data.count == info.st_size
        else { throw Failure.corrupt }
        return (data, info)
    }

    private static func appendQuarantine(_ lines: [String], in dir: Int32) throws {
        let fd = openat(dir, quarantineFile, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Failure.unavailable }
        defer { Darwin.close(fd) }
        _ = try checkFile(fd)
        var payload = Data()
        for line in lines {
            payload.append(Data(line.utf8))
            payload.append(0x0A)
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        try handle.write(contentsOf: payload)
        try handle.synchronize()
    }

    private static func removeFile(in dir: Int32, matching original: stat? = nil) throws {
        if let original {
            guard matches(original, in: dir) else { throw Failure.unavailable }
        }
        if unlinkat(dir, file, 0) != 0, errno != ENOENT {
            throw Failure.unavailable
        }
    }

    /// Atomic rename allows a read through an already opened descriptor.
    private static func replace(_ data: Data, in dir: Int32, original: stat?, name: String = file, limit: Int = maxBytes) throws {
        guard data.count <= limit else { throw Failure.unavailable }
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
            guard renameatx_np(dir, tmp, dir, name, UInt32(RENAME_EXCL)) == 0 else { throw Failure.unavailable }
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
