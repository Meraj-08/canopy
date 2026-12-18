/// Main-actor state owned by LiveSessionController across connection generations.
/// Cancelling a Task cannot retract an AX call or a posted input event.
public struct ActionInterruption: Sendable {
    public struct Ticket: Equatable, Sendable {
        let session: String
        let command: String
    }

    private var executing: Ticket?
    private var awaitingReceipt = false
    public private(set) var needsObservation = false
    public var draining: Bool { executing != nil && needsObservation }

    public init() {}

    /// Hold the local execution slot until the native await actually returns.
    public mutating func begin(session: String, command: String) -> Ticket? {
        guard executing == nil, !needsObservation else { return nil }
        let ticket = Ticket(session: session, command: command)
        executing = ticket
        awaitingReceipt = true
        return ticket
    }

    public mutating func returned(_ ticket: Ticket) {
        if executing == ticket { executing = nil }
    }

    // Result delivery is not a task receipt. A local stop between them is ambiguous.
    public mutating func receivedTaskOutcome() {
        awaitingReceipt = false
    }

    public mutating func stop(serverReportedChange: Bool = false) {
        if serverReportedChange || awaitingReceipt || executing != nil { needsObservation = true }
        awaitingReceipt = false
    }

    /// Consume the first user request after interruption as observation only.
    /// The caller checks generation, connection identity and AX target first.
    public mutating func allowRequestAfterObservation() -> Bool {
        guard executing == nil else { return false }
        if needsObservation {
            needsObservation = false
            return false
        }
        return true
    }
}
