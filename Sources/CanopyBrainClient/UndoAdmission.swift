import Foundation

/// Track the pending Undo separately from the worker and pre-dispatch voice query.
/// Its envelope ID is independent of the signed placement and execution IDs.
public struct UndoAdmission {
    private var pending: String?
    private var worker: String?
    private var voiceQuery: String?

    public var taskStarted: Bool { worker != nil }
    public var isBusy: Bool { pending != nil || taskStarted || voiceQuery != nil }

    public mutating func observingVoice(_ id: String) {
        voiceQuery = id
    }

    public mutating func started(_ id: String?) -> Bool {
        guard let id, !id.isEmpty, worker == nil else { return false }
        if pending == id { pending = nil }
        voiceQuery = nil
        worker = id
        return true
    }

    /// Filter before any controller cleanup, including review and recovery state.
    /// Retirement always passes through, even without a matching request ID.
    public mutating func accept(_ event: BrainServerEvent) -> Bool {
        switch event {
        case .taskUpdated(_, _, let id):
            return finish(id)
        case .undoBusy(let id):
            return release(id)
        case .error:
            return !isBusy
        default:
            return true
        }
    }

    /// A voice query may end before task.started. A pending Undo cannot.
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

    public mutating func clear() { self = Self() }

    mutating func release(_ requestID: String) -> Bool {
        guard pending == requestID else { return false }
        pending = nil
        return !isBusy
    }
}
