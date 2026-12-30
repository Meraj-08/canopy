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
        fileprivate var activationRevision: UInt64?
        fileprivate var uncertaintyAcknowledged: Bool?
    }

    package struct UnresolvedIntentReview {
        package struct Item {
            package let id: UUID
            package let commandCount: Int
        }
        package let items: [Item]
        fileprivate let nonce: UUID
        fileprivate let snapshot: [UUID: Receipt]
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
        return shared?.canAdmitWrites ?? false
    }

    private let lock: FileHandle
    private let journal: URL
    private let key: SymmetricKey
    private let epoch = UUID()
    private var receipts: [UUID: Receipt]
    private var active: Grant?
    // A button click covers only the top native entry on the same live authority.
    // A typed or spoken request has no reservation and requires native review.
    struct UndoRequest {
        let entry: UUID
        let origin, session, bundle: String
        let authority: LiveExecutionAuthority
        let revision: UInt64
        let deadline: ContinuousClock.Instant
    }
    private var undoRequest: UndoRequest?
    private var undoReady = false
    private var undoCommand: String?

    private var unresolvedReviewNonce: UUID?
    private var draining = false
    private var lastCommand: Data?
    private var healthy = true

    // A local clean refusal can pin one comparison before the goal
    // closes. Never carry its grant or content into the next task.
    private var draftRefusal: (id: UUID, pinned: Bool)?

    // Read-only correlation for one approved, definitely unsent move. The executor
    // separately proves the motion veto. Neither the grant nor the AX target is kept.
    private var motionRefusal: (id: UUID, pinned: Bool)?

    package func pinMotionRefusal(_ grant: Grant, command: String) -> Bool {
        guard motionRefusal?.id == grant.id, motionRefusal?.pinned == false,
              lastCommandSettled(grant, command: command),
              status(caller: "local", id: grant.id)?.commands.count == 1 else { return false }
        motionRefusal?.pinned = true
        return true
    }

    package func motionRefusalCurrent(_ id: UUID, finished: Bool) -> Bool {
        guard healthy, !draining, motionRefusal?.id == id, motionRefusal?.pinned == true else { return false }
        // Acknowledgement precedes release. Only a clean finish can survive it.
        if finished { return active == nil && receipts[id]?.state == .finished }
        return active?.id == id && receipts[id]?.state == .admitted
    }

    private var moving: (original: UUID, writer: Grant)?

    package func motionWriterCurrent(_ original: UUID) -> Bool {
        guard let moving else { return motionRefusalCurrent(original, finished: true) }
        return moving.original == original && healthy && !draining && active == moving.writer &&
            receipts[moving.writer.id]?.state == .dispatching
    }

    func moveOnce(_ original: UUID, command: String, request: UUID, approval: UUID,
                  attempt: () async -> DraftCorrectionApproval.Outcome) async -> DraftCorrectionApproval.Outcome {
        guard motionRefusalCurrent(original, finished: true),
              lastCommand == fingerprint(Data(command.utf8)),
              let writer = beginOnce(original, caller: "motion-move", request: request, approval: approval)
        else { return .notSent }
        moving = (original, writer)
        defer { moving = nil }
        let result = await attempt()
        return settleOnce(writer, result)
    }

    fileprivate func pinRefusal(_ grant: Grant, command: String) -> Bool {
        guard draftRefusal?.id == grant.id, draftRefusal?.pinned == false,
              lastCommandSettled(grant, command: command) else { return false }
        draftRefusal?.pinned = true
        return true
    }

    fileprivate func canCorrect(_ original: UUID, command: String) -> Bool {
        canAdmitWrites && active == nil && draftRefusal?.id == original && draftRefusal?.pinned == true &&
            status(caller: "local", id: original)?.state == .finished &&
            lastCommand == fingerprint(Data(command.utf8))
    }

    fileprivate func correct(_ original: UUID, command: String, request: UUID, approval: UUID,
                             attempt: () -> DraftCorrectionApproval.Outcome) -> DraftCorrectionApproval.Outcome {
        guard canCorrect(original, command: command),
              let writer = beginOnce(original, caller: "draft-correction", request: request, approval: approval)
        else { return .notSent }
        return settleOnce(writer, attempt())
    }

    private func beginOnce(_ original: UUID, caller: String, request: UUID, approval: UUID) -> Grant? {
        guard case .accepted(let fresh) = try? admit(caller: caller, request: request.uuidString,
                                                     body: original.uuidString) else { return nil }
        // The grant stays inside the broker. No content, content hash
        // or reusable permission is required in the journal.
        do {
            try consume(fresh, command: approval.uuidString, body: Data(request.uuidString.utf8))
        } catch {
            finish(fresh, stopped: true)
            return nil
        }
        return fresh
    }

    private func settleOnce(_ fresh: Grant, _ result: DraftCorrectionApproval.Outcome) -> DraftCorrectionApproval.Outcome {
        guard active == fresh, !draining, receipts[fresh.id]?.state == .dispatching else {
            receipts[fresh.id]?.state = .unresolved
            finish(fresh, uncertain: true)
            return .uncertain
        }
        active = nil
        switch result {
        case .verified: receipts[fresh.id]?.state = .finished
        case .notSent: receipts[fresh.id]?.state = .stopped
        case .uncertain: receipts[fresh.id]?.state = .unresolved
        }
        // A sync failure disables this writer even if the replacement
        // already installed the known AX outcome. Recovery will see either
        // that outcome or the earlier dispatching receipt, never a new grant.
        var installed = false
        do { try persist(onReplacement: { installed = true }) }
        catch {
            if installed { return result }
            receipts[fresh.id]?.state = .unresolved
            return .uncertain
        }
        return result
    }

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
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_mode & S_IFMT == S_IFREG, info.st_mode & 0o077 == 0 else { throw Failure.unavailable }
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
        var recovered = false
        for (id, receipt) in receipts where receipt.state == .admitted || receipt.state == .dispatching {
            // Only dispatching can leave an effect in flight. A recovered
            // admission remains a receipt for deduplication, without a grant.
            receipts[id]?.state = receipt.state == .dispatching ? .unresolved : .stopped
            recovered = true
        }
        if recovered { try persist() }
    }

    private func fingerprint(_ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: key))
    }

#if DEBUG
    enum JournalFault { case replacement, synchronization }
    var journalFault: JournalFault?
#endif

    private func persist(onReplacement: () -> Void = {}) throws {
        do {
#if DEBUG
            if journalFault == .replacement { throw Failure.unavailable }
#endif
            try JSONEncoder().encode(receipts).write(to: journal, options: .atomic)
            onReplacement()
            let file = try FileHandle(forWritingTo: journal)
            defer { try? file.close() }
#if DEBUG
            if journalFault == .synchronization { throw Failure.unavailable }
#endif
            try file.synchronize()
            let directory = open(journal.deletingLastPathComponent().path,
                                 O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw Failure.unavailable }
            defer { Darwin.close(directory) }
            guard fsync(directory) == 0 else { throw Failure.unavailable }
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

    private var blockingReceipts: [UUID: Receipt] {
        receipts.filter { $0.value.state == .unresolved && $0.value.uncertaintyAcknowledged != true }
    }

    private var canAdmitWrites: Bool { healthy && blockingReceipts.isEmpty }
    package var hasBlockingReceipts: Bool { !blockingReceipts.isEmpty }

    package struct StoppedWrite {
        fileprivate let receipt: Receipt
        fileprivate let command: Data
    }

    /// consume requires .admitted. Every prior command has therefore settled,
    /// and an unresolved command prevents another consume on this grant.
    package func stoppedWrite(_ grant: Grant) -> StoppedWrite? {
        guard active == grant, var receipt = receipts[grant.id],
              receipt.state == .dispatching || receipt.state == .unresolved,
              let lastCommand, receipt.commands[lastCommand] != nil else { return nil }
        // The only permitted change during drain is dispatching -> unresolved.
        receipt.state = .unresolved
        return StoppedWrite(receipt: receipt, command: lastCommand)
    }

    package func matches(_ write: StoppedWrite, command: String) -> Bool {
        healthy && active == nil && !draining &&
            blockingReceipts[write.receipt.id] == write.receipt &&
            fingerprint(Data(command.utf8)) == write.command
    }

    /// Called only after the local click and its matching Brain release.
    package func acknowledgeStoppedWrite(_ write: StoppedWrite, command: String) throws {
        guard matches(write, command: command) else { throw Failure.revoked }
        receipts[write.receipt.id]?.uncertaintyAcknowledged = true
        do { try persist() }
        catch {
            receipts[write.receipt.id] = write.receipt
            throw error
        }
    }

    /// Only the foreground Drive composer calls this entry. The snapshot is
    /// kept in memory and the panel receives only opaque IDs and counts.
    package func beginUnresolvedIntentReview() -> UnresolvedIntentReview? {
        guard healthy, active == nil, !draining else { return nil }
        let snapshot = blockingReceipts
        guard !snapshot.isEmpty else { return nil }
        let nonce = UUID()
        unresolvedReviewNonce = nonce
        let items = snapshot.values.sorted { $0.id.uuidString < $1.id.uuidString }.map {
            UnresolvedIntentReview.Item(id: $0.id, commandCount: $0.commands.count)
        }
        return UnresolvedIntentReview(items: items, nonce: nonce, snapshot: snapshot)
    }

    package func cancelUnresolvedIntentReview(_ review: UnresolvedIntentReview) {
        if unresolvedReviewNonce == review.nonce { unresolvedReviewNonce = nil }
    }

    package func acknowledgeUnresolvedIntent(_ review: UnresolvedIntentReview, manuallyInspected: Bool) throws {
        guard unresolvedReviewNonce == review.nonce else { throw Failure.revoked }
        unresolvedReviewNonce = nil
        guard manuallyInspected, healthy, active == nil, !draining,
              blockingReceipts == review.snapshot else { throw Failure.revoked }
        for id in review.snapshot.keys {
            receipts[id]?.uncertaintyAcknowledged = true
        }
        do { try persist() }
        catch {
            for (id, prior) in review.snapshot { receipts[id] = prior }
            throw error
        }
    }

    func activeTaskID(caller: String) -> UUID? {
        guard let active else { return nil }
        return status(caller: caller, id: active.id)?.id
    }

    func goalAdmissionStatus(available: Bool) -> String {
        guard healthy else { return "unavailable" }
        guard active == nil else { return "busy" }
        guard canAdmitWrites else { return "unavailable" }
        return available ? "available" : "busy"
    }

    public func admit(caller: String, request: String, body: String, available: Bool = true) throws -> Admission {
        let client = fingerprint(Data(caller.utf8)), requestID = fingerprint(Data(request.utf8))
        let digest = fingerprint(Data(body.utf8))
        if let prior = receipts.values.first(where: { $0.caller == client && $0.request == requestID }) {
            guard prior.digest == digest else { throw Failure.conflict }
            return .existing(prior)
        }
        guard healthy else { throw Failure.unavailable }
        guard active == nil else { throw Failure.busy }
        // The journal has no target identity. Every new writer could overlap
        // with the unknown effect, regardless of caller or request identifier.
        guard canAdmitWrites else { throw Failure.unavailable }
        guard available else { throw Failure.busy }
        let grant = Grant(id: UUID(), epoch: epoch, nonce: UUID())
        receipts[grant.id] = Receipt(id: grant.id, state: .admitted, caller: client, request: requestID, digest: digest)
        do { try persist() }
        catch { receipts[grant.id] = nil; throw error }
        active = grant
        undoRequest = nil
        undoReady = false
        undoCommand = nil
        draftRefusal = nil
        motionRefusal = nil
        lastCommand = nil
        attempts = [:]
        retryAttempts = [:]
        pendingAttempt = nil
        sentInputs = []
        askedInputs = []
        askedNames = []
        sentNames = []
        declinedNames = [:]
        verifiedNavigation = []
        reopenedName = nil
        declined = []
        (pendingInput, reopened) = (nil, nil)
        return .accepted(grant)
    }

    func bindUndo(_ grant: Grant, request: UndoRequest) -> Bool {
        guard active == grant, !draining, undoRequest == nil, undoCommand == nil,
              receipts[grant.id]?.commands.isEmpty == true else { return false }
        undoRequest = request
        return true
    }

    func readyUndo(_ grant: Grant, session: String, entry: UUID) -> Bool {
        guard active == grant, !draining, !undoReady, undoCommand == nil, let request = undoRequest,
              request.session == session, request.entry == entry,
              request.authority.activeRevision == request.revision,
              ContinuousClock.now < request.deadline else { return false }
        undoReady = true
        return true
    }

    func isButtonUndo(_ grant: Grant) -> Bool {
        active == grant && undoRequest != nil
    }

    enum UndoConsent { case button, review }
    func undoConsent(_ grant: Grant, command: String, entry: UUID,
                     authority: LiveExecutionAuthority) -> UndoConsent? {
        guard healthy, active == grant, !draining, receipts[grant.id]?.state == .dispatching,
              undoCommand == command, !Task.isCancelled else { return nil }
        guard let request = undoRequest else { return .review }
        guard undoReady, request.authority === authority, request.entry == entry,
              request.revision == authority.activeRevision, ContinuousClock.now < request.deadline
        else { return nil }
        return .button
    }

    public static func local(_ body: String) throws -> Grant {
        guard let shared else { throw Failure.unavailable }
        return try shared.local(body)
    }

    package func local(_ body: String) throws -> Grant {
        guard case .accepted(let grant) = try admit(
            caller: "local", request: UUID().uuidString, body: body
        ) else { throw Failure.unavailable }
        return grant
    }

    /// Commit the spent command and in-flight state together before calling the adapter.
    public func consume(_ grant: Grant, command: String, body: Data) throws {
        if active == grant, undoRequest != nil {
            undoCommand = command
            throw Failure.revoked
        }
        try consume(grant, command: command, body: body, isActivation: false, alreadyActive: false)
    }

    /// Returns true when a different visible row needs its own approval.
    @discardableResult
    func consumeDesktopAction(_ grant: Grant, action: DesktopAction, sessionID: String,
                              sourceBundle: String?, target: Int? = nil, name: ControlName? = nil,
                              selection: [String]? = nil,
                              asking: Bool = false, general: Bool = true,
                              stillVisible: (Int) -> Bool = { _ in false }) throws -> Bool {
        let undo = action.kind == "move_window" && action.args.position == "undo"
        if undo || undoRequest != nil {
            guard active == grant, undoCommand == nil else { throw Failure.revoked }
            // Spend even a mismatched reply. A replacement command needs fresh intent.
            undoCommand = action.id
            guard undo, let origin = action.args.value, !origin.isEmpty else { throw Failure.revoked }
            if let request = undoRequest {
                guard undoReady, request.session == sessionID, request.origin == origin,
                      request.bundle == action.permit?.targetApp,
                      request.authority.activeRevision == request.revision,
                      ContinuousClock.now < request.deadline else { throw Failure.revoked }
            }
        }
        let destination = action.args.target.flatMap { DesktopAppLauncher.applications[$0.lowercased()] }
        // Older sessions keep their one rule: the same body never runs twice.
        let input = Self.steps.contains(action.kind) ? Input(action, bundle: sourceBundle, target: target, selection: selection) : nil
        guard asking || !repeats(input, name: name), input.map(declined.contains) != true else { throw Failure.revoked }
        var askAboutTwin = false
        if let input, let name, let old = declinedNames[NamedInput(input, name)] {
            // Only a separate observed button can be a new row. If an old one
            // vanished, the proposed element might just be its redraw.
            guard input.kind == "ax_press", input.target != nil,
                  old.allSatisfy({ $0.map(stillVisible) == true }) else { throw Failure.revoked }
            askAboutTwin = true
        }
        // A fresh observation can supply a previously unknown selection. Only a
        // proven-unsent retry may carry its attempt across that identity change.
        let body = action.signedContent(signature: sessionID, includeRepeat: false)
        let digest = fingerprint(body)
        let times = input.map { max(attempts[$0, default: 0], retryAttempts[digest, default: 0]) } ?? 0
        try consume(grant, command: action.id, body: body,
                    isActivation: action.kind == "open", alreadyActive: destination != nil && sourceBundle == destination,
                    attempt: general ? times : 0)
        if let input { attempts[input] = times + 1 }
        retryAttempts[digest] = nil
        pendingAttempt = general && input != nil ? (digest, times + 1) : nil
        pendingInput = input
        pendingName = name
        pendingQuestion = asking || askAboutTwin || action.args.review == "required"
        return askAboutTwin
    }

    /// What an input does and to which control, whatever number or review flag
    /// the planner used for it this time.
    private struct Input: Hashable {
        let kind: String
        let bundle: String?
        let target: Int?
        let details: [String?]

        var isReturn: Bool { kind == "press" && details[3] == "return" }

        init(_ action: DesktopAction, bundle: String?, target: Int?, selection: [String]? = nil) {
            kind = action.kind == "click" ? "ax_press" : action.kind
            self.bundle = bundle
            self.target = target
            let args = action.args
            var common: [String?] = [target == nil ? action.element.map(String.init) : nil, args.text, args.value,
                       args.keys.map { ActionRisk.canonicalKeys($0) ?? $0 }, args.target] +
                [args.x, args.y, args.dx, args.dy].map { $0.map(String.init) }
            if action.kind == "everyday" { common += [args.operation] + args.everydayFields }
            if action.kind == "mail" { common += [args.operation, args.count.map(String.init)] }
            if let selection, !selection.isEmpty {
                common.append("sel:" + selection.joined(separator: "\u{1F}"))
            }
            details = ManipulationDispatch.kinds.contains(action.kind)
                ? common + [args.operation, args.canvas_op, args.points, args.app, args.dest_app,
                            args.display, args.dest_display, args.modifiers, args.button, args.count.map(String.init), args.expect]
                : common
        }
    }

    // Held in memory for the active grant only. No loaded receipt can repeat.
    struct ControlName: Hashable {
        let role: String
        let label: String
    }

    private struct NamedInput: Hashable {
        let name: ControlName?
        let kind: String
        let bundle: String?
        let details: [String?]

        init(_ input: Input, _ name: ControlName?) {
            // An approved Return can itself move focus away from the original field.
            self.name = input.isReturn ? nil : name
            kind = input.kind
            bundle = input.bundle
            details = Array(input.details.dropFirst())
        }
    }

    private var pendingName: ControlName?
    private var pendingQuestion = false
    private var askedInputs = Set<Input>()
    private var askedNames = Set<NamedInput>()
    private var sentNames = Set<NamedInput>()
    private var declinedNames: [NamedInput: Set<Int?>] = [:]
    private var verifiedNavigation = Set<Input>()
    private var reopenedName: NamedInput?
    private static let navigation: Set<String> = ["scroll", "focus"]
    private var attempts: [Input: Int] = [:]
    private var retryAttempts: [Data: Int] = [:]
    private var pendingAttempt: (digest: Data, next: Int)?
    private var sentInputs = Set<Input>()
    /// Refused for good, for example by the user. Asking at once again would only nag.
    private var declined = Set<Input>()
    private var pendingInput: Input?
    /// The last input sent, if something changed right after it.
    private var reopened: Input?

    private func repeats(_ input: Input?, name: ControlName?) -> Bool {
        guard let input else { return false }
        let named = NamedInput(input, name)
        if askedInputs.contains(input) || askedNames.contains(named) { return true }
        if verifiedNavigation.contains(input) { return false }
        if sentInputs.contains(input) { return reopened != input }
        return sentNames.contains(named) && reopenedName != named
    }

    /// The same input may already have reached this control. Only the user can
    /// decide to send it again.
    func mayHaveRun(_ action: DesktopAction, sourceBundle: String?, target: Int?, name: ControlName? = nil,
                    selection: [String]? = nil) -> Bool {
        Self.steps.contains(action.kind) && repeats(Input(action, bundle: sourceBundle, target: target, selection: selection), name: name)
    }

    private func settleInput(_ result: DesktopResult, opens: Bool) {
        guard let input = pendingInput else { return }
        pendingInput = nil
        if let pendingAttempt, result.canLookAgain, !result.partialChange {
            retryAttempts[pendingAttempt.digest] = pendingAttempt.next
        }
        pendingAttempt = nil
        // A refused command was never an input. It reopens only itself.
        guard result.dispatchCertainty != .notSent else {
            if !result.retryable {
                declined.insert(input)
                if let pendingName {
                    declinedNames[NamedInput(input, pendingName), default: []].insert(input.target)
                }
            }
            return
        }
        let named = NamedInput(input, pendingName)
        if Self.navigation.contains(input.kind) {
            verifiedNavigation.remove(input)
            if result.verified && result.dispatchCertainty == .observedEffect { verifiedNavigation.insert(input) }
        } else {
            declined = []
            declinedNames = [:]
        }
        // Without a field name a verified edit cannot safely be distinguished
        // from the same edit in a freshly drawn field.
        if pendingName != nil || (result.verified && ["type", "ax_set"].contains(input.kind)) {
            sentNames.insert(named)
        }
        reopenedName = opens && pendingName != nil ? named : nil
        if pendingQuestion || result.approved {
            askedInputs.insert(input)
            if pendingName != nil || input.isReturn { askedNames.insert(named) }
        }
        sentInputs.insert(input)
        reopened = opens ? input : nil
    }

    /// Pressing "Next" twice is ordinary use of an app. The same input is new
    /// intent only after a change seen right after it, before any other input.
    private static let steps: Set<String> = ManipulationDispatch.kinds.union([
        "ax_press", "click", "press", "menu", "mail", "everyday", "select", "type", "ax_set", "focus", "scroll", "pixel_click"
    ])

    /// Text can not reopen itself: typing the same words again would double them.
    static func opensStep(_ action: DesktopAction, _ result: DesktopResult) -> Bool {
        guard steps.contains(action.kind), action.kind != "type", action.kind != "ax_set" else { return false }
        if navigation.contains(action.kind) {
            return result.verified && result.dispatchCertainty == .observedEffect
        }
        return result.dispatchCertainty == .dispatched && result.changeObserved
    }

    private func consume(_ grant: Grant, command: String, body: Data, isActivation: Bool,
                         alreadyActive: Bool, attempt: Int = 0) throws {
        guard healthy, active == grant, !draining, var receipt = receipts[grant.id],
              receipt.state == .admitted else { throw Failure.revoked }
        let id = fingerprint(Data(command.utf8))
        // Only verified app changes open a fresh namespace for activation bodies.
        // Transport IDs still remain single-use for the entire grant.
        var revision = receipt.activationRevision ?? 0
        if alreadyActive && revision > 0 { revision -= 1 }
        let scopedBody = isActivation ? Data("activation:\(revision):".utf8) + body :
            attempt > 0 ? Data("step:\(attempt):".utf8) + body : body
        let digest = fingerprint(scopedBody)
        if let old = receipt.commands[id] { throw old == digest || attempt > 0 ? Failure.revoked : Failure.conflict }
        // A new transport ID cannot turn the same effect into fresh intent.
        guard !receipt.commands.values.contains(digest) else { throw Failure.revoked }
        draftRefusal = nil
        motionRefusal = nil
        lastCommand = id
        receipt.commands[id] = digest
        receipt.state = .dispatching
        receipts[grant.id] = receipt
        do { try persist() }
        catch { receipts[grant.id]?.state = .unresolved; throw error }
    }

    /// Read only. Neither the command nor a declined input is reopened.
    func lastCommandSettled(_ grant: Grant, command: String) -> Bool {
        guard healthy, active == grant, !draining, let receipt = receipts[grant.id],
              receipt.state == .admitted, let lastCommand else { return false }
        return lastCommand == fingerprint(Data(command.utf8)) && receipt.commands[lastCommand] != nil
    }

    /// A native refusal leaves the goal available for a fresh command.
    /// The refused command and its digest remain spent.
    func returned(_ grant: Grant, result: DesktopResult, verifiedAppTransition: Bool = false, opensStep: Bool = false) {
        if draftRefusal?.id == grant.id { draftRefusal = nil }
        if motionRefusal?.id == grant.id { motionRefusal = nil }
        // A duplicate reply for a stopped goal must not settle a newer pending input.
        guard active == grant, receipts[grant.id]?.state == .dispatching else { return }
        if result.isCleanUnsentResult { draftRefusal = (grant.id, false) }
        if result.approved, !result.ok, !result.verified, !result.retryable, result.dispatchCertainty == .notSent,
           !result.partialChange, !result.changeObserved, result.evidence.isEmpty {
            motionRefusal = (grant.id, false)
        }
        let settled = (result.verified && result.dispatchCertainty == .observedEffect)
            || result.settledPartial
            || result.dispatchCertainty == .notSent
            || (result.ok && !result.verified && result.dispatchCertainty == .dispatched)
        returned(grant, verified: settled,
                 advanceActivation: result.verified && result.dispatchCertainty == .observedEffect && verifiedAppTransition)
        settleInput(result, opens: opensStep)
    }

    public func returned(_ grant: Grant, verified: Bool) {
        if draftRefusal?.id == grant.id { draftRefusal = nil }
        if motionRefusal?.id == grant.id { motionRefusal = nil }
        returned(grant, verified: verified, advanceActivation: false)
    }

    private func returned(_ grant: Grant, verified: Bool, advanceActivation: Bool) {
        guard active == grant, receipts[grant.id]?.state == .dispatching else { return }
        if advanceActivation && !draining, let receipt = receipts[grant.id] {
            receipts[grant.id]?.activationRevision = (receipt.activationRevision ?? 0) &+ 1
        }
        receipts[grant.id]?.state = verified ? (draining ? .stopped : .admitted) : .unresolved
        if draining { active = nil; draining = false }
        try? persist()
    }

    /// The executor installs this path only for its in-memory interrupted-edit
    /// proof. The stopped grant stays spent and no loaded receipt can use it.
    func reconcileInterruptedEdit(_ grant: Grant) -> Bool {
        guard healthy, grant.epoch == epoch, active == nil || active == grant,
              receipts[grant.id]?.state == .unresolved,
              receipts[grant.id]?.uncertaintyAcknowledged != true else { return false }
        receipts[grant.id]?.state = .stopped
        if active == grant { active = nil }
        do {
            try persist()
            return true
        } catch {
            receipts[grant.id]?.state = .unresolved
            return false
        }
    }

    public func finish(_ grant: Grant, stopped: Bool = false, uncertain: Bool = false) {
        guard active == grant else { return }
        undoRequest = nil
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

/// Retained by the original comparison's read closure. No grant survives
/// through this interface. The broker checks the closed task by its ID.
@MainActor
final class DraftCorrectionTarget {
    private let review: DraftReview
    private let broker: ExecutionBroker
    private let original: UUID
    private let gate: LiveExecutionAuthority
    private let inspect: (Bool) -> String?
    private let write: (String) -> Bool
    private var spent = false

    init?<Handle: Equatable>(review: DraftReview, broker: ExecutionBroker, grant: ExecutionBroker.Grant,
                             gate: LiveExecutionAuthority, window: Handle, field: Handle,
                             read: @escaping (Bool) -> (Handle, [Handle], String)?,
                             write: @escaping (String) -> Bool) {
        guard broker.pinRefusal(grant, command: review.command),
              review.task == review.fresh.origin.draftTaskID, review.current else { return nil }
        self.review = review
        self.broker = broker
        original = grant.id
        self.gate = gate
        inspect = { after in
            guard let (win, fields, text) = read(after), win == window, fields == [field] else { return nil }
            return text
        }
        self.write = write
    }

    func take(_ match: DraftComparison.Match, request: UUID, revision: UUID, replacement: String,
              current: @escaping @MainActor () -> Bool) -> DraftCorrectionApproval? {
        guard !spent else { return nil }
        spent = true
        guard match.review == review, match.isCurrent(for: gate), current(),
              !replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              replacement.hashValue != review.declinedHash,
              broker.canCorrect(original, command: review.command) else { return nil }
        return DraftCorrectionApproval(request: request, revision: revision, replacement: replacement) { [self] id in
            guard current(), match.isCurrent(for: gate) else { return .notSent }
            return broker.correct(original, command: review.command, request: request, approval: id) {
                let origin = review.fresh.origin
                guard current(), match.isCurrent(for: gate), inspect(false)?.isEmpty == true,
                      current(), match.isCurrent(for: gate),
                      gate.commitDraftCorrection(id, revision: origin.revision, deadline: match.deadline,
                                                 expiresAt: review.permitExpiry) else { return .notSent }

                // A failed AX call may still have changed the editor. Never
                // turn its return code or a later matching value into a retry.
                let exact = write(replacement) && current() && match.current &&
                    gate.allowsCommittedWrite(revision: origin.revision, commandID: id.uuidString) &&
                    gate.stopTimingSnapshot().stopRequestedAt == nil &&
                    inspect(true)?.utf8.elementsEqual(replacement.utf8) == true &&
                    current() && match.current
                return gate.finishOnce(id, exact: exact, deadline: match.deadline) ? .verified : .uncertain
            }
        }
    }
}

/// One explicit insert action. A historical match,
/// a completed comparison or a read-only acknowledgement cannot dispatch.
@MainActor
final class DraftCorrectionApproval {
    typealias Outcome = DraftCorrectionReview.Outcome
    let id = UUID()
    private let request, revision: UUID
    private var insert: ((UUID, String) -> Outcome)?

    fileprivate init(request: UUID, revision: UUID, replacement: String, insert: @escaping (UUID) -> Outcome) {
        self.request = request
        self.revision = revision
        self.insert = { id, answer in
            guard answer.utf8.elementsEqual(replacement.utf8) else { return .notSent }
            return insert(id)
        }
    }

    func cancel() { insert = nil }

    func answer(id: UUID, request: UUID, revision: UUID, replacement: String, approved: Bool) -> Outcome {
        let attempt = insert
        cancel()
        guard approved, id == self.id, request == self.request, revision == self.revision,
              let attempt else { return .notSent }
        return attempt(id, replacement)
    }
}

#if DEBUG
/// An isolated socket exercise. The private grant cannot be used by an app
/// adapter. There is no input driver or callback at the simulated write.
@MainActor
package final class DeferredCommandProbe {
    private let broker: ExecutionBroker
    private let grant: ExecutionBroker.Grant
    private let authority: LiveExecutionAuthority
    private let revision: UInt64
    private let token: String
    private let session: String
    private let bundle: String
    private let binding: CaptureGrantBinding
    private var permits = LocalPermitGuard()
    private enum Phase { case original, retired, validating, closed }
    private var phase = Phase.original
    struct Receipt: Sendable {
        let session, command, permit: String
        let question: UUID
        let raw: DesktopResult
    }
    private var receipt: Receipt?
    private var retired: DesktopAction?
    private var fresh: DesktopAction?
    package var isClosed: Bool { phase == .closed }

    /// Private test owner response. A prepared command alone is never consent.
    package struct Decision: Decodable, Equatable {
        enum Vote: String, Decodable { case commit, veto }
        let vote: Vote
        let session, task, command, permit: String
        let question, request: UUID
    }

    private var expected: Decision?
    private var accepted = false
    package private(set) var permitConsumes = 0
    package private(set) var brokerConsumes = 0
    package private(set) var effects = 0

    package init(directory: URL, authority: LiveExecutionAuthority, token: String,
                 session: String, bundle: String, binding: CaptureGrantBinding) throws {
        guard let revision = authority.activeRevision, authority.mode == .drive,
              binding.isActionable, !token.isEmpty else { throw ExecutionBroker.Failure.revoked }
        self.authority = authority
        self.revision = revision
        self.token = token
        self.session = session
        self.bundle = bundle
        self.binding = binding
        broker = try ExecutionBroker(directory: directory)
        grant = try broker.local("Isolated deferred approval")
    }

    package static func content(of action: DesktopAction) -> Data? {
        let args = action.args
        guard action.kind == "type", args.review == "required", args.text?.isEmpty == false,
              !args.hasRepeat, !args.hasExtendedManipulation, args.save_stamp == nil,
              args.everydayFields.allSatisfy({ $0 == nil }), action.referenceOwner == nil,
              args.value == nil, args.keys == nil, args.target == nil, args.app == nil,
              args.position == nil, args.button == nil, args.expect == nil, args.count == nil,
              args.x == nil, args.y == nil, args.dx == nil, args.dy == nil, args.ms == nil
        else { return nil }
        return action.signedContent(signature: "")
    }

    private func begin(_ action: DesktopAction) -> Bool {
        guard let permit = action.permit, authority.activeRevision == revision,
              authority.awaitingFirstWrite(of: action.id),
              permits.authorize(action, ownerToken: token, sessionID: session, bundleID: bundle,
                                now: Date().timeIntervalSince1970, binding: binding, authority: authority)
        else { return false }
        permitConsumes += 1
        guard authority.beginCommand(revision: revision, expiresAt: permit.expiresAt, commandID: action.id)
        else { return false }
        do {
            try broker.consumeDesktopAction(grant, action: action, sessionID: session, sourceBundle: bundle)
            brokerConsumes += 1
            return true
        } catch {
            _ = authority.endCommand(.refused("Grant unavailable"))
            return false
        }
    }

    /// The caller has already received an explicit Wait. Check the raw result
    /// before endCommand can normalize it. Preserve both spent journal entries.
    package func retire(_ original: DesktopAction, question: UUID, raw: DesktopResult) -> Bool {
        guard phase == .original else { return false }
        phase = .closed
        guard raw.isCleanUnsentResult, let permit = original.permit, Self.content(of: original) != nil, begin(original) else {
            broker.finish(grant, stopped: true)
            return false
        }
        let settled = authority.endCommand(raw)
        guard settled == raw, authority.activeRevision == revision,
              broker.retireForProbe(grant, command: original.id) else {
            broker.returned(grant, result: settled)
            broker.finish(grant, stopped: true)
            return false
        }
        receipt = Receipt(session: session, command: original.id, permit: permit.permitID, question: question, raw: raw)
        retired = original
        phase = .retired
        return true
    }

    /// Negative control through the unmodified refusal path.
    package func decline(_ original: DesktopAction) -> DesktopResult? {
        guard phase == .original else { return nil }
        phase = .closed
        defer { broker.finish(grant, stopped: true) }
        guard Self.content(of: original) != nil, begin(original) else { return nil }
        let refusal = authority.endCommand(.refused("Declined"))
        broker.returned(grant, result: refusal)
        return refusal
    }

    /// Probe both replay fences after cleanup without using an input adapter.
    package func rejectsReplay() -> Bool {
        guard phase == .retired, let retired, let permit = retired.permit else { return false }
        var copy = permits
        guard case .failure(.replayed) = copy.verifyAndConsume(permit, expectedTarget: bundle, now: permit.issuedAt)
        else { return false }
        do {
            try broker.consumeDesktopAction(grant, action: retired, sessionID: session, sourceBundle: bundle)
            return false
        } catch ExecutionBroker.Failure.revoked { return true }
        catch { return false }
    }

    func takeReceipt() -> Receipt? {
        guard phase == .retired, authority.activeRevision == revision else { return nil }
        defer { receipt = nil }
        return receipt
    }

    package func validate(_ action: DesktopAction, task: String, question: UUID, request: UUID) -> Bool {
        guard phase == .retired, receipt == nil, let retired else { return false }
        phase = .validating
        guard let permit = action.permit, action.id != retired.id, permit.permitID != retired.permit?.permitID,
              Self.content(of: action) == Self.content(of: retired), begin(action) else {
            close()
            return false
        }
        fresh = action
        expected = Decision(vote: .commit, session: session, task: task, command: action.id,
                            permit: permit.permitID, question: question, request: request)
        return true
    }

    package func accept(_ decision: Decision?) -> Bool {
        guard phase == .validating, let expected else { return false }
        self.expected = nil
        guard decision == expected else {
            close()
            return false
        }
        accepted = true
        return true
    }

    package func ready(_ action: DesktopAction, on gate: LiveExecutionAuthority) -> Bool {
        phase == .validating && gate === authority && authority.activeRevision == revision &&
            action == fresh && authority.awaitingFirstWrite(of: action.id) &&
            (action.permit?.expiresAt ?? 0) > Date().timeIntervalSince1970
    }

    package func finish() -> DesktopResult {
        guard phase == .validating, accepted, let action = fresh else { return .refused("No fresh command") }
        phase = .closed
        fresh = nil
        let result: DesktopResult
        if authority.activeRevision == revision, authority.awaitingFirstWrite(of: action.id),
           authority.commitWrite() {
            effects += 1
            result = .success("Simulated edit")
        } else {
            result = .refused("Withdrawn")
        }
        let settled = authority.endCommand(result)
        broker.returned(grant, result: settled)
        broker.finish(grant, stopped: !settled.verified)
        return settled
    }

    package func close() {
        guard phase != .closed else { return }
        phase = .closed
        if fresh != nil {
            fresh = nil
            broker.returned(grant, result: authority.endCommand(.refused("Withdrawn")))
        }
        broker.finish(grant, stopped: true)
    }
}

extension ExecutionBroker {
    /// Only the isolated probe can release a deferred attempt. Normal refusal
    /// continues to populate declined and declinedNames through returned().
    fileprivate func retireForProbe(_ grant: Grant, command: String) -> Bool {
        guard healthy, !draining, active == grant, receipts[grant.id]?.state == .dispatching,
              lastCommand == fingerprint(Data(command.utf8)), pendingQuestion,
              pendingInput?.kind == "type", pendingAttempt != nil else { return false }
        pendingInput = nil
        pendingName = nil
        pendingAttempt = nil
        pendingQuestion = false
        receipts[grant.id]?.state = .admitted
        do { try persist() } catch { return false }
        return true
    }
}
#endif
