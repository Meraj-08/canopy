import Combine
import Darwin
import Foundation

package enum PairedObservationView: String, Sendable {
    case task, window
}

package enum PairedObservationRefusal: String, Error {
    case unpaired
    case notAllowed = "not_allowed"
    case taskUnavailable = "task_unavailable"
    case windowNotShared = "window_not_shared"
    case privateWindow = "private_window"
    case secretOnScreen = "secret_on_screen"
    case sensitiveTask = "sensitive_task"
}

enum PairedObservationRead {
    static func run<Value: Sendable>(_ scan: @escaping @Sendable () throws -> Value) async throws -> Value {
        let reading = Task.detached(priority: .userInitiated) { try scan() }
        return try await withTaskCancellationHandler {
            try await reading.value
        } onCancel: {
            reading.cancel()
        }
    }
}

extension WindowCaptureScope {
    static func allowsObservationText(_ fragments: [String]) -> Bool {
        let text = fragments.joined(separator: "\n")
        return text.utf8.count <= 8_192 && !RequestSecrets.blocks(text) &&
            ScreenSecrets.area(text, online: true) != nil
    }
}

package struct PairedObservationPayload: Encodable, Equatable {
    package struct Step: Codable, Equatable {
        private enum CodingKeys: String, CodingKey { case summary, result }

        package let summary: String
        package let result: String?

        package init(summary: String, result: String?) {
            self.summary = summary
            self.result = result
        }

        package func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(summary, forKey: .summary)
            try values.encode(result, forKey: .result)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case version = "observation_version"
        case taskID = "task_id"
        case steps, result, description, untrusted
    }

    let taskID: String
    private let steps: [Step]?
    private let result: String?
    private let description: String?

    package init(taskID: String, steps: [Step], result: String? = nil) {
        self.taskID = taskID
        self.steps = steps
        self.result = result
        self.description = nil
    }

    package init(taskID: String, description: String) {
        self.taskID = taskID
        self.description = description
        self.steps = nil
        self.result = nil
    }

    var view: PairedObservationView { description == nil ? .task : .window }

    var textIsSafe: Bool {
        var fragments = steps?.flatMap { [$0.summary, $0.result].compactMap { $0 } } ?? []
        if let result { fragments.append(result) }
        if let description { fragments.append(description) }
        return WindowCaptureScope.allowsObservationText(fragments)
    }

    package func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(1, forKey: .version)
        try values.encode(taskID, forKey: .taskID)
        try values.encode(true, forKey: .untrusted)
        if let steps {
            try values.encode(steps, forKey: .steps)
            try values.encode(result, forKey: .result)
        } else {
            try values.encode(description, forKey: .description)
        }
    }
}

/// Kernel identity of the actual socket peer, including its process version.
/// A credential on its own cannot inherit another process's observation grant.
package struct PairedObservationPeer: Equatable, Sendable {
    let auditIdentity: Data

    init?(socket: Int32) {
        var token = audit_token_t()
        var size = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(socket, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &size) == 0,
              size == socklen_t(MemoryLayout<audit_token_t>.size) else { return nil }
        auditIdentity = withUnsafeBytes(of: &token) { Data($0) }
    }

    package init(auditIdentity: Data) { self.auditIdentity = auditIdentity }
}

@MainActor
package final class PairedObservationConsent: ObservableObject {
    package struct Agent: Identifiable, Equatable {
        package let id: UUID
        package let label: String
        package let allowed: Bool
    }

    private struct Pair {
        var id = UUID()
        let peer: PairedObservationPeer
        let label: String
        var permission: UUID?
        var nextRead: ContinuousClock.Instant?
    }

    struct Permit {
        let caller: String
        let peer: PairedObservationPeer
        let permission: UUID
        let agentID: UUID
        let agentLabel: String
    }

    @Published package private(set) var agents: [Agent] = []
    private var pairs: [String: Pair] = [:]

    package init() {}

    /// A grant belongs to one process. A different peer for the same caller
    /// starts off again. Returns the agent whose grant was dropped, if any.
    @discardableResult
    package func registerPeer(_ peer: PairedObservationPeer, caller: String) -> UUID? {
        let previous = pairs[caller]
        if previous?.peer == peer { return nil }
        let label = "Paired agent " + String(caller.prefix(8)).uppercased()
        pairs[caller] = Pair(peer: peer, label: label)
        refresh()
        return previous?.permission == nil ? nil : previous?.id
    }

    package func setAllowed(_ allowed: Bool, for id: UUID) {
        guard let item = pairs.first(where: { $0.value.id == id }),
              (item.value.permission != nil) != allowed else { return }
        pairs[item.key]?.permission = allowed ? UUID() : nil
        refresh()
    }

    func remove(caller: String) {
        if pairs.removeValue(forKey: caller) != nil { refresh() }
    }

    func begin(caller: String, peer: PairedObservationPeer, now: ContinuousClock.Instant) -> Permit? {
        guard let pair = pairs[caller], pair.peer == peer, let permission = pair.permission,
              pair.nextRead.map({ now >= $0 }) ?? true else { return nil }
        pairs[caller]?.nextRead = now + .seconds(1)
        return Permit(caller: caller, peer: peer, permission: permission,
                      agentID: pair.id, agentLabel: pair.label)
    }

    func isCurrent(_ permit: Permit) -> Bool {
        guard let pair = pairs[permit.caller] else { return false }
        return pair.peer == permit.peer && pair.permission == permit.permission
    }

    func agent(caller: String, peer: PairedObservationPeer) -> Agent? {
        guard let pair = pairs[caller], pair.peer == peer, pair.permission != nil else { return nil }
        return agents.first { $0.id == pair.id }
    }

    package func revision(for agent: UUID) -> UUID? {
        pairs.values.first { $0.id == agent }?.permission
    }

    private func refresh() {
        agents = pairs.values.sorted(by: { $0.label < $1.label }).map {
            Agent(id: $0.id, label: $0.label, allowed: $0.permission != nil)
        }
    }
}

/// Native work and the final authority check are kept apart so a suspended
/// read cannot retain permission to send.
@MainActor
package struct PreparedPairedObservation {
    package let payload: PairedObservationPayload
    package let isCurrent: () -> Bool
    package let record: (String) -> Bool

    package init(payload: PairedObservationPayload, isCurrent: @escaping () -> Bool,
                 record: @escaping (String) -> Bool) {
        self.payload = payload
        self.isCurrent = isCurrent
        self.record = record
    }
}
