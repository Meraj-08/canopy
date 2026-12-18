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

    public func permitsLocalWorkflow(agentRunning: Bool, liveEnabled: Bool) -> Bool {
        !agentRunning && !liveEnabled && executing == nil
    }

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

    /// Called only after sending a fresh observation of the interrupted target.
    public mutating func observedRecoveryTarget() {
        guard executing == nil else { return }
        needsObservation = false
    }
}

/// Owned by the WebSocket actor. The receiver can cancel the child even while
/// the main-actor event consumer is suspended waiting for that child to finish.
struct NativeActionSlot {
    private var current: Task<DesktopResult, Never>?
    private var retired = false

    mutating func begin(_ operation: @escaping @MainActor @Sendable () async -> DesktopResult)
        -> Task<DesktopResult, Never>? {
        guard !retired, current == nil, !Task.isCancelled else { return nil }
        let task = Task { @MainActor in
            guard !Task.isCancelled else { return DesktopResult.interrupted }
            return await operation()
        }
        current = task
        return task
    }

    // Parse and invalidate on the receiver actor, before the event is queued
    // behind the active action on the main actor.
    mutating func receive(_ text: String, sessionID: String) -> BrainServerEvent? {
        guard !retired, let event = BrainServerEvent.parse(jsonString: text, expectedSession: sessionID)
        else { return nil }
        if case .interruptedMutation = event { retire() }
        return event
    }

    mutating func retire() {
        retired = true
        current?.cancel()
    }

    var busy: Bool { current != nil }
    mutating func returned() { current = nil }
}
