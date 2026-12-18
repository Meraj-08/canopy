import Foundation

/// Track pending Undo and typed requests separately from worker and voice ownership.
/// Each envelope ID is independent of the signed placement and execution IDs.
public struct UndoAdmission {
    private var pending: String?
    private var typed: String?
    private var worker: String?
    private var voiceQuery: String?

    public var taskStarted: Bool { worker != nil }
    public var isBusy: Bool { pending != nil || typed != nil || taskStarted || voiceQuery != nil }

    public mutating func observingVoice(_ id: String) {
        voiceQuery = id
    }

    public mutating func started(_ id: String?) -> Bool {
        guard let id, !id.isEmpty, worker == nil else { return false }
        if pending == id { pending = nil }
        if typed == id { typed = nil }
        voiceQuery = nil
        worker = id
        return true
    }

    /// Filter before any controller cleanup, including review and recovery state.
    /// Retirement always passes through, even without a matching request ID.
    public mutating func accept(_ event: BrainServerEvent) -> Bool {
        switch event {
        case .taskUpdated(let status, _, let id):
            // Cancellation may win before the worker emits task.started.
            if status == "stopped", let id {
                if pending == id { return release(id) }
                if typed == id { return abandonText(id) }
            }
            return finish(id)
        case .textRejected(let id, _):
            return abandonText(id)
        case .undoBusy(let id):
            return release(id)
        case .error:
            return !isBusy
        default:
            return true
        }
    }

    /// Voice observation can also terminate with a stale target before dispatch.
    private mutating func finish(_ id: String?) -> Bool {
        guard let id, id == (worker ?? voiceQuery) else { return false }
        worker = nil
        voiceQuery = nil
        return true
    }

    public init() {}

    public mutating func begin() -> String {
        let id = UUID().uuidString.prefix(16).lowercased()
        pending = id
        return id
    }

    public mutating func beginText() -> String {
        let id = UUID().uuidString.prefix(16).lowercased()
        typed = id
        return id
    }

    /// A late send failure must not release a newer request or a started worker.
    public mutating func abandonText(_ id: String) -> Bool {
        guard typed == id else { return false }
        typed = nil
        return !isBusy
    }

    public mutating func clear() { self = Self() }

    mutating func release(_ requestID: String) -> Bool {
        guard pending == requestID else { return false }
        pending = nil
        return !isBusy
    }
}
