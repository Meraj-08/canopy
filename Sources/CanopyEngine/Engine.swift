import Foundation

/// A plan is a list of user-approved outcomes. Each observation determines the
/// next operation. An operation ID is single-use inside its goal, even on timeout.
public enum Observation: Sendable, Equatable {
    case ready(id: String, label: String)
    case waiting(String)
    case satisfied(String)
    case blocked(String)
}

@MainActor
public protocol Goal: AnyObject {
    var title: String { get }
    var timeout: Duration { get }
    func observe(previousEvidence: String?) async throws -> Observation
    func dispatch(_ id: String) async throws
    func close()
}

public extension Goal {
    var timeout: Duration { .seconds(10) }
    func close() {}
}

public struct Limits: Sendable {
    public let actions: Int
    public let observations: Int
    public let duration: Duration
    public let interval: Duration

    public init(actions: Int = 15, observations: Int = 500,
                duration: Duration = .seconds(90), interval: Duration = .milliseconds(200)) {
        self.actions = actions
        self.observations = observations
        self.duration = duration
        self.interval = interval
    }
}

public enum Phase: String, Codable, Sendable {
    case started, observing, dispatching, waiting, verified, blocked, uncertain, stopped, complete
}

public struct Event: Sendable, Equatable {
    public let run: UUID
    public let index: Int
    public let phase: Phase
    public let detail: String
    public let milliseconds: Int
}

public struct Run: Sendable {
    public let id: UUID
    public let phase: Phase
    public let events: [Event]
    public let actions: Int
    public let observations: Int
    public internal(set) var issue: RunIssue? = nil
    public var complete: Bool { phase == .complete }
}

@MainActor
public final class ExecutionEngine {
    private let limits: Limits
    private var active: UUID?
    public init(limits: Limits = Limits()) { self.limits = limits }

    public func execute(_ goals: [any Goal], update: (Event) -> Void = { _ in }) async -> Run {
        let run = UUID()
        let start = ContinuousClock.now
        var index = 0
        var events = [Event]()
        var actions = 0
        var reads = 0
        var previous: String?
        var issue: RunIssue?
        func emit(_ phase: Phase, _ detail: String) {
            if let last = events.last, phase == .waiting, last.phase == phase, last.detail == detail { return }
            let d = start.duration(to: .now).components
            let ms = Int(d.seconds * 1000 + d.attoseconds / 1_000_000_000_000_000)
            let event = Event(run: run, index: index, phase: phase, detail: detail, milliseconds: ms)
            events.append(event)
            update(event)
        }
        func finish(_ phase: Phase, _ detail: String) -> Run {
            emit(phase, detail)
            return Run(id: run, phase: phase, events: events, actions: actions, observations: reads, issue: issue)
        }
        guard active == nil else { return finish(.blocked, "A run already owns the action lane.") }
        guard (1...5).contains(goals.count), Set(goals.map { ObjectIdentifier($0) }).count == goals.count else {
            return finish(.blocked, "Provide one to five distinct goal sessions.")
        }
        active = run
        defer { active = nil }
        emit(.started, "Reviewed \(goals.count) goal(s)")
        let end = start.advanced(by: limits.duration)
        for (offset, goal) in goals.enumerated() {
            index = offset + 1
            defer { goal.close() }
            var issued = Set<String>()
            let deadline = min(end, ContinuousClock.now.advanced(by: goal.timeout))
            func stop(_ reason: String, _ code: RunIssue = .declined) -> Run {
                issue = Task.isCancelled ? .cancelled : code
                if issued.isEmpty { return finish(Task.isCancelled ? .stopped : .blocked, reason) }
                return finish(.uncertain, reason + " Check the last action before retrying.")
            }
            emit(.observing, goal.title)
            do {
                while true {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else { return stop("Goal timed out.", .timeout) }
                    guard reads < limits.observations else {
                        return stop("Observation budget exhausted.", .budget)
                    }
                    reads += 1
                    let state = try await goal.observe(previousEvidence: previous)
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else { return stop("Observation timed out.", .timeout) }
                    switch state {
                    case .satisfied(let evidence):
                        guard !evidence.isEmpty else { return stop("Missing evidence.", .missingEvidence) }
                        previous = evidence
                        emit(.verified, evidence)
                    case .blocked(let reason):
                        return stop(reason)
                    case .waiting(let reason):
                        emit(.waiting, reason)
                        try await Task.sleep(for: min(limits.interval, max(.zero, ContinuousClock.now.duration(to: deadline))))
                        continue
                    case .ready(let id, let label):
                        guard !id.isEmpty, issued.insert(id).inserted else {
                            return stop("The same action was requested again without verification.", .duplicateAction)
                        }
                        guard actions < limits.actions else {
                            issued.remove(id)
                            return stop("Action budget exhausted.", .budget)
                        }
                        emit(.dispatching, label)
                        try Task.checkCancellation()
                        guard ContinuousClock.now < deadline else { return stop("Action expired.", .timeout) }
                        actions += 1
                        try await goal.dispatch(id)
                        continue
                    }
                    break
                }
            } catch {
                let code = (error as? any ClassifiedIssue)?.runIssue ?? .other
                return stop(Task.isCancelled ? "Stopped." : error.localizedDescription, code)
            }
        }
        return finish(.complete, "All \(goals.count) goals verified.")
    }
}
