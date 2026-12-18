import Foundation

/// An Undo waiting for admission owns the busy indicator only until a task starts.
/// Its envelope ID is independent of the signed placement and execution IDs.
public struct UndoAdmission {
    private var pending: String?

    public init() {}

    public mutating func begin() -> String {
        let id = UUID().uuidString.prefix(16).lowercased()
        pending = id
        return id
    }

    public mutating func clear() { pending = nil }

    public mutating func release(_ requestID: String, taskStarted: Bool) -> Bool {
        guard pending == requestID else { return false }
        clear()
        return !taskStarted
    }
}
