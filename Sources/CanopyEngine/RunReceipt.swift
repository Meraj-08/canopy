import Foundation

/// A timing record for one local execution. Construct it by projecting the
/// allowed fields, never by serializing raw events and removing known secrets.
/// Relative times start when the engine takes the plan, after user review.
public struct RunReceipt: Codable, Equatable, Sendable {
    public struct Mark: Codable, Equatable, Sendable {
        /// Zero denotes a run-level event before the first goal starts.
        public let index: Int
        public let phase: Phase
        public let milliseconds: Int
    }

    public struct GoalTiming: Equatable, Sendable {
        public let index: Int
        public let phase: Phase
        public let startedMS: Int
        public let durationMS: Int
        /// Relative to this goal's start, unlike the run-wide dispatch time.
        public let firstDispatchMS: Int?
        public let actions: Int
        /// Waiting signals may be coalesced. This counts intervals observed
        /// in the event stream, never polls or network requests.
        public let waitingMS: Int
    }

    public let issue: RunIssue?
    public let version: Int
    public let id: UUID
    public let phase: Phase
    public let actions: Int
    public let observations: Int
    public let timeline: [Mark]

    public init(_ run: Run) {
        issue = run.issue
        version = 1
        id = run.id
        phase = run.phase
        actions = run.actions
        observations = run.observations
        timeline = run.events.compactMap { event in
            guard event.run == run.id else { return nil }
            return Mark(index: event.index, phase: event.phase, milliseconds: event.milliseconds)
        }
    }

    public var durationMS: Int { timeline.last?.milliseconds ?? 0 }
    public var firstVerifiedMS: Int? { timeline.first { $0.phase == .verified }?.milliseconds }

    /// Dispatch is announced before the final cancellation check. Only count
    /// announcements covered by the engine's actual action count. This records
    /// the start of an attempt, never an acknowledgement from another app.
    public var firstDispatchMS: Int? {
        guard actions > 0 else { return nil }
        return timeline.first { $0.phase == .dispatching }?.milliseconds
    }

    public var verifiedGoals: Int { timeline.filter { $0.phase == .verified }.count }

    /// Derive durations from the timeline to avoid a second source of truth
    /// in persisted receipts. A rejected plan has no started goals.
    public var goals: [GoalTiming] {
        var remaining = actions
        let grouped = Dictionary(grouping: timeline.filter { $0.index > 0 && $0.phase != .complete },
                                 by: \.index)
        return grouped.keys.sorted().compactMap { index in
            guard let marks = grouped[index], let start = marks.first, start.phase == .observing,
                  let end = marks.last, start.milliseconds >= 0, end.milliseconds >= start.milliseconds
            else { return nil }

            var last = start
            var waited = 0
            var first: Int?
            var attempted = 0
            for mark in marks {
                guard mark.milliseconds >= last.milliseconds else { return nil }
                if last.phase == .waiting {
                    waited += mark.milliseconds - last.milliseconds
                }
                if mark.phase == .dispatching && remaining > 0 {
                    remaining -= 1
                    attempted += 1
                    if first == nil { first = mark.milliseconds - start.milliseconds }
                }
                last = mark
            }
            return GoalTiming(index: index, phase: end.phase, startedMS: start.milliseconds,
                              durationMS: end.milliseconds - start.milliseconds, firstDispatchMS: first,
                              actions: attempted, waitingMS: waited)
        }
    }

    public var summary: String {
        var fields = ["\(durationMS) ms total"]
        if let firstDispatchMS { fields.append("first dispatch \(firstDispatchMS) ms") }
        if let firstVerifiedMS { fields.append("first verified \(firstVerifiedMS) ms") }
        return fields.joined(separator: " · ")
    }
}
