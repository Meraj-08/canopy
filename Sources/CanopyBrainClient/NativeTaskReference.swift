import Foundation

struct ReferenceOwner: Decodable, Sendable, Equatable {
    let owner: UUID
    let task_id: String
    let provider: String
}

public struct ReferenceRequest: Decodable, Sendable, Equatable {
    let owner: UUID
    let task_id: String
    let provider: String
    let cmd_id: String
    let challenge: UUID
    let handle: UUID

    func reply(valid: Bool) -> [String: Any] {
        ["owner": owner.uuidString.lowercased(), "cmd_id": cmd_id,
         "challenge": challenge.uuidString.lowercased(), "handle": handle.uuidString.lowercased(),
         "valid": valid]
    }
}

package struct ReferenceCreation: Sendable {
    let owner: UUID
    let command: String
    let scope: VolatileLiveScope
    let handle: UUID

    func wire() throws -> [String: Any] {
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(scope))
        return ["owner": owner.uuidString.lowercased(), "cmd_id": command,
                "scope": encoded, "handle": handle.uuidString.lowercased()]
    }
}

/// A verified result may be consulted by the next command only. The AX
/// comparison stays on the main actor. Never attach it to a receipt.
@MainActor
final class NativeTaskReference {
    private var entry: ReferenceCreation?
    private var check: (() -> Bool)?
    private var expires: ContinuousClock.Instant = .now
    private var timer: Task<Void, Never>?

    func revoke() {
        timer?.cancel()
        timer = nil
        entry = nil
        check = nil
    }

    func issue(_ owner: ReferenceOwner, command: String, scope: VolatileLiveScope,
               now: ContinuousClock.Instant = .now, check: @escaping () -> Bool) -> ReferenceCreation? {
        revoke()
        guard scope.isComplete, !command.isEmpty, scope.taskID == owner.task_id,
              scope.provider == owner.provider, owner.owner != nullIdentity, check() else { return nil }
        let created = ReferenceCreation(owner: owner.owner, command: command, scope: scope, handle: UUID())
        entry = created
        self.check = check
        expires = now + VolatileTaskHandleRegistry.defaultTTL
        timer = Task { [weak self, expires] in
            try? await Task.sleep(until: expires, clock: .continuous)
            if !Task.isCancelled { self?.revoke() }
        }
        return created
    }

    func consume(_ request: ReferenceRequest, now: () -> ContinuousClock.Instant = { .now }) -> Bool {
        defer { revoke() }
        guard let entry, request.challenge != nullIdentity, entry.handle == request.handle,
              entry.owner == request.owner, entry.command == request.cmd_id,
              entry.scope.taskID == request.task_id, entry.scope.provider == request.provider,
              now() < expires, check?() == true, now() < expires else { return false }
        return self.entry?.handle == entry.handle
    }
}
