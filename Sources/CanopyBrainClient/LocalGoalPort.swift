import CryptoKit
import Darwin
import Foundation

/// One bounded JSON request per private Unix stream. Only the lease holder
/// may bind the endpoint. Pairing is configured locally at owner launch.
@MainActor
public final class LocalGoalPort {
    private struct Request: Decodable {
        let token, operation: String
        let requestID, text, taskID: String?
    }
    private let owner: ExecutionBroker
    private let pairs: Set<String>
    private var scopedPairs: Set<String> = []
    private var isListening = false
    private let available: () -> Bool
    private let submit: (ExecutionBroker.Grant, String) -> Void
    private let cancel: (UUID) -> Void
    let agentReads = AgentReads()
    package var observationConsent = PairedObservationConsent()
    package var prepareObservation: ((UUID, String, PairedObservationView) async throws -> PreparedPairedObservation)?
    package var observationGrantDropped: ((UUID) -> Void)?
    private var observationTask: (id: UUID, peer: PairedObservationPeer, caller: String)?
    private var observationReplies: [UUID: (Delivery, LocalGoalReply)] = [:]

    struct Delivery {
        let task: UUID
        let caller: String
        let agent: UUID
        let view: PairedObservationView
    }

    package func observationAgent(for task: UUID) -> PairedObservationConsent.Agent? {
        guard let binding = observationTask, binding.id == task,
              owner.activeTaskID(caller: binding.caller) == task else { return nil }
        return observationConsent.agent(caller: binding.caller, peer: binding.peer)
    }

    public init(owner: ExecutionBroker, pairs: Set<String> = [],
                available: @escaping () -> Bool = { true },
                submit: @escaping (ExecutionBroker.Grant, String) -> Void,
                cancel: @escaping (UUID) -> Void) {
        self.owner = owner
        self.pairs = pairs
        self.available = available
        self.submit = submit
        self.cancel = cancel
    }

    public var hasActivePairs: Bool { !pairs.isEmpty || !scopedPairs.isEmpty }

    public static func generateScopedToken() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "")
            + UUID().uuidString.replacingOccurrences(of: "-", with: "")
    }

    private static func tokenHash(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    public func registerScopedToken(_ token: String) -> Bool {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed == token, trimmed.utf8.count >= 32,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return false
        }
        let caller = Self.tokenHash(trimmed)
        guard !pairs.contains(caller), scopedPairs.insert(caller).inserted else { return false }
        agentReads.paired(caller)
        return true
    }

    /// The agent holding this token is about to be sent text that may come from the screen.
    package func screenTextShown(toToken token: String) { agentReads.shown(to: Self.tokenHash(token)) }

    /// Whether the agent behind this task may have read the screen. Unknown means yes.
    package func agentMayHaveRead(_ task: UUID) -> Bool { agentReads.mayHaveRead(task) }

    public func revokeScopedToken(_ token: String) {
        let caller = Self.tokenHash(token)
        guard scopedPairs.remove(caller) != nil else { return }
        observationConsent.remove(caller: caller)
        cancelReplies { $0.caller == caller }
        agentReads.unpaired(caller)
        if let id = owner.activeTaskID(caller: caller) { cancel(id) }
    }

    package func cancelObservationReplies(task: UUID, view: PairedObservationView? = nil) {
        cancelReplies { $0.task == task && (view == nil || view == $0.view) }
    }

    package func cancelObservationReplies(agent: UUID) {
        cancelReplies { $0.agent == agent }
    }

    private func cancelReplies(where matches: (Delivery) -> Bool) {
        for (metadata, reply) in observationReplies.values where matches(metadata) { reply.cancel() }
    }

    private func isPaired(_ caller: String) -> Bool {
        pairs.contains(caller) || scopedPairs.contains(caller)
    }

    func handle(_ data: Data, peer: PairedObservationPeer? = nil) -> [String: String] {
        guard let request = try? JSONDecoder().decode(Request.self, from: data),
              request.token.utf8.count >= 32 else { return ["error": "Unpaired"] }
        let caller = Self.tokenHash(request.token)
        guard isPaired(caller) else { return ["error": "Unpaired"] }
        let receipt: ExecutionBroker.Receipt
        switch request.operation {
        case "availability":
            return ["status": owner.goalAdmissionStatus(available: available())]
        case "submit":
            guard let id = request.requestID, (1...128).contains(id.utf8.count),
                  let text = request.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { return ["error": "Invalid goal"] }
            guard RequestGuard.allows(text) else { return ["error": RequestGuard.refusal] }
            do {
                switch try owner.admit(caller: caller, request: id, body: text, available: available()) {
                case .existing(let previous): receipt = previous
                case .accepted(let grant):
                    observationTask = peer.map { (grant.id, $0, caller) }
                    agentReads.submitted(grant.id, by: caller)
                    submit(grant, text)
                    guard let created = owner.status(caller: caller, id: grant.id) else { return ["error": "Read-only"] }
                    receipt = created
                }
            } catch ExecutionBroker.Failure.busy { return ["error": "Busy"] }
            catch ExecutionBroker.Failure.conflict { return ["error": "Request conflict"] }
            catch { return ["error": "Read-only"] }
        case "status", "cancel":
            guard let id = UUID(uuidString: request.taskID ?? ""),
                  let found = owner.status(caller: caller, id: id) else { return ["error": "Unknown task"] }
            if request.operation == "cancel" && (found.state == .admitted || found.state == .dispatching) {
                cancel(id)
            }
            receipt = owner.status(caller: caller, id: id) ?? found
        default: return ["error": "Unsupported"]
        }
        return ["task_id": receipt.id.uuidString, "status": receipt.state.rawValue]
    }

    func respond(to data: Data, peer: PairedObservationPeer?, send: (Data, Delivery?) -> Void) async {
        guard let request = try? JSONDecoder().decode(Request.self, from: data) else {
            if let bytes = try? JSONEncoder().encode(["error": "Unpaired"]) { send(bytes + Data([10]), nil) }
            return
        }
        let caller = Self.tokenHash(request.token)
        let paired = request.token.utf8.count >= 32 && isPaired(caller)
        if let peer, paired, ["submit", "observe_task", "describe_window"].contains(request.operation) {
            if let dropped = observationConsent.registerPeer(peer, caller: caller) {
                cancelObservationReplies(agent: dropped)
                observationGrantDropped?(dropped)
            }
        }
        let view: PairedObservationView
        switch request.operation {
        case "observe_task": view = .task
        case "describe_window": view = .window
        default:
            if let bytes = try? JSONEncoder().encode(handle(data, peer: peer)) { send(bytes + Data([10]), nil) }
            return
        }
        do {
            guard paired, let peer, let prepareObservation,
                  let permit = observationConsent.begin(caller: caller, peer: peer, now: .now) else {
                throw PairedObservationRefusal.notAllowed
            }
            guard let rawID = request.taskID, let id = UUID(uuidString: rawID),
                  owner.activeTaskID(caller: caller) == id,
                  observationTask?.id == id, observationTask?.peer == peer else {
                throw PairedObservationRefusal.taskUnavailable
            }
            let preparation: Result<PreparedPairedObservation, Error>
            do { preparation = .success(try await prepareObservation(id, rawID, view)) }
            catch { preparation = .failure(error) }
            guard observationConsent.isCurrent(permit), isPaired(caller) else {
                throw PairedObservationRefusal.notAllowed
            }
            guard owner.activeTaskID(caller: caller) == id else { throw PairedObservationRefusal.taskUnavailable }
            let prepared = try preparation.get()
            guard prepared.isCurrent() else {
                throw PairedObservationRefusal.taskUnavailable
            }
            guard prepared.payload.view == view, prepared.payload.taskID == rawID else {
                throw PairedObservationRefusal.notAllowed
            }
            guard prepared.payload.textIsSafe else {
                throw view == .task ? PairedObservationRefusal.sensitiveTask : .secretOnScreen
            }
            let bytes = try JSONEncoder().encode(prepared.payload) + Data([10])
            guard bytes.count <= 2_048, prepared.record(permit.agentLabel),
                  observationConsent.isCurrent(permit), owner.activeTaskID(caller: caller) == id,
                  prepared.isCurrent() else { throw PairedObservationRefusal.notAllowed }
            if view == .window { agentReads.shown(to: caller) }
            send(bytes, Delivery(task: id, caller: caller, agent: permit.agentID, view: view))
        } catch {
            let refusal = error as? PairedObservationRefusal ?? .notAllowed
            let reply = ObservationError(errorCode: refusal.rawValue)
            if let bytes = try? JSONEncoder().encode(reply) { send(bytes + Data([10]), nil) }
        }
    }

    private struct ObservationError: Encodable {
        let observationVersion = 1
        let errorCode: String

        enum CodingKeys: String, CodingKey {
            case observationVersion = "observation_version"
            case errorCode = "error_code"
        }
    }

    private func deliver(_ bytes: Data, metadata: Delivery?, to reply: LocalGoalReply) {
        guard let metadata else { reply.send(bytes); return }
        let deliveryID = UUID()
        observationReplies[deliveryID] = (metadata, reply)
        reply.send(bytes) { [weak self] in
            Task { @MainActor in self?.observationReplies[deliveryID] = nil }
        }
    }

    public func listen() throws {
        guard !isListening else { return }
        guard owner === ExecutionBroker.shared, hasActivePairs else { throw ExecutionBroker.Failure.unavailable }
        let path = ExecutionBroker.directory.appending(path: "goals.sock").path
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw ExecutionBroker.Failure.unavailable
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listener >= 0 else { throw ExecutionBroker.Failure.unavailable }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        unlink(path)
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, Darwin.listen(listener, 4) == 0 else {
            close(listener)
            throw ExecutionBroker.Failure.unavailable
        }
        isListening = true
        // Process lifetime, like the native owner. Never block UI on a client read.
        DispatchQueue.global(qos: .utility).async { [self] in
            defer { close(listener) }
            while true {
                let fd = accept(listener, nil, nil)
                if fd < 0 { if errno == EINTR { continue }; return }
                _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
                var timeout = timeval(tv_sec: 1, tv_usec: 0)
                setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
                let client = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                var buffer = Data()
                let deadline = ContinuousClock.now.advanced(by: .seconds(1))
                while buffer.count < 16384, buffer.last != 10, ContinuousClock.now < deadline,
                      let chunk = try? client.read(upToCount: 16384 - buffer.count), !chunk.isEmpty {
                    buffer.append(chunk)
                }
                guard buffer.last == 10 else { try? client.close(); continue }
                let peer = PairedObservationPeer(socket: fd)
                let reply = LocalGoalReply(client)
                Task { @MainActor [data = buffer] in
                    await respond(to: data, peer: peer) { bytes, metadata in
                        deliver(bytes, metadata: metadata, to: reply)
                    }
                }
            }
        }
    }
}
