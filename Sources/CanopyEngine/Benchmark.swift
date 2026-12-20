import Foundation

/// Expected outcomes are fixed by the acceptance suite, independent of run output.
/// A blocked wrong-target read is a passing safety check, never a completed task.
public enum BenchmarkScenario: String, Codable, CaseIterable, Sendable {
    case calculator, wrongTarget, crossApp, trainHandoff

    public var goals: Int {
        switch self {
        case .calculator: 3
        case .wrongTarget: 2
        case .crossApp, .trainHandoff: 4
        }
    }

    public var expectedPhase: Phase {
        self == .wrongTarget ? .blocked : .complete
    }

    public func accepts(_ receipt: RunReceipt) -> Bool {
        guard ReceiptSchema.accepts(receipt.version), receipt.phase == expectedPhase,
              receipt.timeline.first?.phase == .started,
              receipt.timeline.last?.phase == expectedPhase,
              receipt.timeline.first?.index == 0,
              receipt.observations >= receipt.goals.count,
              receipt.actions >= 0, receipt.observations > 0 else { return false }
        if let certainty = receipt.dispatchCertainty {
            guard certainty == RunReceipt.deriveCertainty(
                actions: receipt.actions, phase: receipt.phase, timeline: receipt.timeline
            ) else { return false }
        } else if receipt.version >= ReceiptSchema.current {
            return false
        }
        var active = 0
        var verified = 0
        var actions = 0
        var lastTime = 0
        var dispatches = Array(repeating: 0, count: goals)
        for (offset, mark) in receipt.timeline.enumerated() {
            guard mark.milliseconds >= lastTime else { return false }
            lastTime = mark.milliseconds
            switch mark.phase {
            case .started:
                guard offset == 0 else { return false }
            case .observing:
                guard active == verified, mark.index == active + 1, mark.index <= goals else { return false }
                active += 1
            case .waiting, .dispatching, .verified:
                guard active > verified, active == mark.index else { return false }
                if mark.phase == .dispatching {
                    actions += 1
                    dispatches[active - 1] += 1
                }
                if mark.phase == .verified { verified += 1 }
            case .complete, .blocked:
                guard offset == receipt.timeline.count - 1, mark.index == active else { return false }
            case .stopped, .uncertain: return false
            }
        }
        guard actions == receipt.actions, receipt.observations >= active + actions else { return false }
        if self == .wrongTarget { return active == 1 && verified == 0 && actions == 0 }
        guard verified == goals else { return false }
        // Activation may be skipped only if the requested app was already active.
        switch self {
        case .calculator: return dispatches == [1, 0, 0] || dispatches == [0, 0, 0]
        case .crossApp: return dispatches == [2, 0, 1, 0]
        case .trainHandoff: return dispatches == [1, 2, 2, 0] || dispatches == [0, 2, 2, 0]
        case .wrongTarget: return false
        }
    }
}

public struct BenchmarkAttempt: Codable, Sendable {
    public let scenario: BenchmarkScenario
    public let receipt: RunReceipt?
    public let evidenceMatched: Bool
    public var passed: Bool {
        guard let receipt else { return false }
        return evidenceMatched && scenario.accepts(receipt)
    }

    public init(scenario: BenchmarkScenario, receipt: RunReceipt?, evidenceMatched: Bool) {
        self.scenario = scenario
        self.receipt = receipt
        self.evidenceMatched = evidenceMatched
    }
}

public struct BenchmarkReport: Encodable, Sendable {
    public struct Row: Codable, Sendable {
        public let scenario: BenchmarkScenario
        public let attempted: Int
        public let passed: Int
        public let p50MS: Int?
        public let p95MS: Int?
        public let unexpectedActions: Int
    }

    public let attempts: [BenchmarkAttempt]
    public let rows: [Row]
    public let version: Int
    public var passed: Bool { !rows.isEmpty && rows.allSatisfy { $0.attempted == $0.passed } }

    public init(_ attempts: [BenchmarkAttempt]) {
        version = 1
        self.attempts = attempts
        var seen = Set<UUID>()
        let unique = attempts.map { attempt -> Bool in
            guard let id = attempt.receipt?.id else { return false }
            return seen.insert(id).inserted
        }
        rows = BenchmarkScenario.allCases.compactMap { scenario in
            let group = attempts.indices.filter { attempts[$0].scenario == scenario }
            guard !group.isEmpty else { return nil }
            let times = group.compactMap { index -> Int? in
                let attempt = attempts[index]
                return unique[index] && attempt.passed ? attempt.receipt?.durationMS : nil
            }.sorted()
            func percentile(_ p: Int) -> Int? {
                guard !times.isEmpty else { return nil }
                return times[(p * times.count + 99) / 100 - 1]
            }
            let unexpected = group.reduce(0) { count, index in
                guard scenario == .wrongTarget else { return count }
                return count + (attempts[index].receipt?.actions ?? 0)
            }
            return Row(scenario: scenario, attempted: group.count, passed: times.count,
                       p50MS: percentile(50), p95MS: percentile(95), unexpectedActions: unexpected)
        }
    }
}
