import Foundation
import Testing
@testable import CanopyEngine

@MainActor private final class Probe: Goal {
    let title = "Test"
    // A zero-interval wait still yields the main actor. Let the run budget
    // bound these scripted observations even when other suites occupy it.
    let timeout = Limits().duration
    var states: [Observation]
    var calls = [String]()
    var previous: String?
    var closed = false
    var onRead: (() async -> Void)?
    var fail = false
    init(_ states: Observation...) { self.states = states }
    func observe(previousEvidence: String?) async -> Observation {
        previous = previousEvidence
        await onRead?()
        return states.isEmpty ? .waiting("delayed") : states.removeFirst()
    }
    func dispatch(_ id: String) throws {
        calls.append(id)
        if fail { throw CocoaError(.fileWriteUnknown) }
    }
    func close() { closed = true }
}

@MainActor struct EngineTests {
    let action = Observation.ready(id: "write", label: "Write")
    let done = Observation.satisfied("Observed")
    let engine = ExecutionEngine(limits: Limits(observations: 12, interval: .zero))

    @Test func feedbackAndEvidence() async {
        let a = Probe(.waiting("loading"), action, .waiting("applying"), .ready(id:"open",label:"Open"),done)
        let b = Probe(done)
        let result = await engine.execute([a,b])
        #expect(result.complete)
        #expect(result.observations == 6)
        #expect(result.actions == 2)
        #expect(b.previous == "Observed")
        #expect(a.closed && b.closed)
        #expect(result.events.map(\.milliseconds) == result.events.map(\.milliseconds).sorted())
    }

    @Test func neverRepeatAmbiguousWrite() async {
        let a = Probe(action, action, done)
        let b = Probe(action,done)
        let result = await engine.execute([a,b])
        #expect(result.phase == .uncertain)
        #expect(a.calls == ["write"])
        #expect(b.calls.isEmpty && !b.closed)
    }

    @Test func boundedNoProgress() async {
        let a = Probe()
        let result = await engine.execute([a])
        #expect(result.phase == .blocked)
        #expect(result.issue == .budget)
        #expect(result.observations == 12)
        #expect(result.events.filter { $0.phase == .waiting }.count == 1)
        #expect(a.closed)
    }

    @Test func disallowReentry() async {
        let a = Probe(done)
        a.onRead = {
            let result = await engine.execute([Probe(done)])
            #expect(result.phase == .blocked)
        }
        let result = await engine.execute([a])
        #expect(result.complete)
    }

    @Test func uncertainDispatch() async {
        let a = Probe(action, done)
        a.fail = true
        let result = await engine.execute([a])
        #expect(result.phase == .uncertain)
        #expect(a.calls.count == 1 && a.closed)
    }

    @Test func cancellationDuringObservation() async {
        let a = Probe(action,done)
        a.onRead = { withUnsafeCurrentTask { $0?.cancel() } }
        let result = await Task { await engine.execute([a]) }.value
        #expect(result.phase == .stopped)
        #expect(a.calls.isEmpty && a.closed)
    }

    @Test func expiredObservationCannotAct() async {
        let a = Probe(action)
        a.onRead = { try? await Task.sleep(for: .milliseconds(20)) }
        let result = await ExecutionEngine(limits: Limits(duration:.milliseconds(5))).execute([a])
        #expect(result.phase == .blocked && a.calls.isEmpty)
        #expect(result.issue == .timeout)
    }

    @Test func budgetAcrossGoals() async {
        let a = Probe(action,done), b = Probe(action,done)
        let result = await ExecutionEngine(limits: Limits(actions:1)).execute([a,b])
        #expect(!result.complete && result.actions == 1)
        #expect(a.closed && b.closed && b.calls.isEmpty)
    }

    @Test func noFabricatedSuccess() async {
        let a = Probe(.satisfied(""))
        let empty = await engine.execute([])
        let reused = await engine.execute([a,a])
        let missing = await engine.execute([a])
        #expect(!empty.complete && !reused.complete && !missing.complete)
    }
}
