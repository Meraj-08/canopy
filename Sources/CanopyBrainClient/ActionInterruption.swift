import Foundation

/// Main-actor state owned by LiveSessionController across connection generations.
/// Cancelling a Task cannot retract an AX call or a posted input event.
public struct ActionInterruption: Sendable {
    public struct Ticket: Equatable, Sendable {
        let session: String
        let command: String
    }

    private var executing: Ticket?
    private var awaitingReceipt = false
    private var activeTurn: String?
    public private(set) var settlingTurn: String?
    private var settlementReceived = false
    public private(set) var recoveryID: String?
    private var recoverySent = false
    private var recoveryAccepted = false
    public var permitsRequest: Bool { recoveryID == nil && activeTurn == nil && !awaitingReceipt && executing == nil }
    public var permitsUndo: Bool { permitsRequest && !needsObservation }

    // Apply this filter before changing UI, review state, or local evidence.
    // A voice query can end before task.started and owns its own outcome.
    public mutating func acceptLifecycle(_ event: BrainServerEvent) -> Bool {
        switch event {
        case .voiceObservation(let turn):
            guard permitsUndo else { return false }
            activeTurn = turn
        case .taskStarted(_, _, let turn):
            guard let turn, !turn.isEmpty, !needsObservation, settlingTurn == nil,
                  activeTurn == nil || activeTurn == turn else { return false }
            activeTurn = turn
        case .taskUpdated(_, _, let turn):
            guard let turn, turn == activeTurn, executing == nil, settlingTurn == nil else { return false }
            settlingTurn = turn
        case .taskSettled(let turn):
            guard turn == settlingTurn, turn == activeTurn, !settlementReceived else { return false }
            settlementReceived = true
        case .taskReady(let turn):
            guard settlementReceived, turn == settlingTurn, turn == activeTurn, !needsObservation else { return false }
            settlementReceived = false
            activeTurn = nil
            settlingTurn = nil
            awaitingReceipt = false
            recoveryTarget = nil
        default:
            break
        }
        return true
    }

    public private(set) var recoveryTarget: RecoveryTarget?

    public mutating func rememberTarget(_ target: RecoveryTarget?) {
        guard !needsObservation, settlingTurn == nil else { return }
        recoveryTarget = target
    }

    public private(set) var needsObservation = false
    public var draining: Bool { executing != nil && needsObservation }

    public init() {}

    public func permitsLocalWorkflow(agentRunning: Bool, liveEnabled: Bool) -> Bool {
        !agentRunning && !liveEnabled && permitsRequest
    }

    /// Hold the local execution slot until the native await actually returns.
    public mutating func begin(session: String, command: String) -> Ticket? {
        guard executing == nil, !needsObservation, settlingTurn == nil else { return nil }
        let ticket = Ticket(session: session, command: command)
        executing = ticket
        awaitingReceipt = true
        return ticket
    }

    public mutating func returned(_ ticket: Ticket) {
        if executing == ticket { executing = nil }
    }

    public mutating func stop(serverReportedChange: Bool = false) {
        if serverReportedChange || awaitingReceipt || executing != nil { needsObservation = true }
        settlementReceived = false
        recoveryID = nil
        activeTurn = nil
        settlingTurn = nil
        awaitingReceipt = false
        if !needsObservation { recoveryTarget = nil }
    }

    public mutating func beginRecovery() -> String? {
        guard needsObservation, permitsRequest, recoveryTarget != nil else { return nil }
        recoveryID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        recoverySent = false
        recoveryAccepted = false
        return recoveryID
    }

    // Either the incoming acknowledgment or the local send can finish first.
    // A failed send, stale acknowledgment or disconnect cannot release recovery.
    public mutating func recoveryProgress(id: String, acceptedBundle: String? = nil) -> Bool {
        guard needsObservation, recoveryID == id else { return false }
        if let acceptedBundle {
            guard recoveryTarget?.bundleID == acceptedBundle else { return false }
            recoveryAccepted = true
        } else {
            recoverySent = true
        }
        guard recoverySent && recoveryAccepted else { return false }
        recoveryID = nil
        needsObservation = false
        recoveryTarget = nil
        return true
    }
}

/// Owned by the WebSocket actor. The receiver can cancel the child even while
/// the main-actor event consumer is suspended waiting for that child to finish.
struct NativeActionSlot {
    private var current: Task<DesktopResult, Never>?
    private var retired = false
    private var deliveries: [UUID: Task<Void, Error>] = [:]

    mutating func track(_ id: UUID, _ child: Task<Void, Error>) { deliveries[id] = child }
    mutating func removeDelivery(_ id: UUID) { deliveries[id] = nil }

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
        for child in deliveries.values { child.cancel() }
    }

    // The controller can still be suspended in capture after the child returns.
    func requireDelivery() throws {
        guard !retired, !Task.isCancelled else { throw CancellationError() }
    }

    var busy: Bool { current != nil }
    mutating func returned() { current = nil }
}
