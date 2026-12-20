import Foundation
import Testing
@testable import CanopyEngine

struct RunReceiptTests {
    private func sample() -> Run {
        let id = UUID()
        let marks: [(Int, Phase, Int)] = [
            (0, .started, 0),
            (1, .observing, 1), (1, .verified, 10),
            (2, .observing, 11), (2, .waiting, 14), (2, .waiting, 19),
            (2, .dispatching, 25), (2, .waiting, 26), (2, .dispatching, 38),
            (2, .verified, 50), (2, .complete, 55)
        ]
        let events = marks.map { index, phase, time in
            Event(run: id, index: index, phase: phase,
                  detail: "privateDraft नाम https://example.org/?key=secret", milliseconds: time)
        }
        return Run(id: id, phase: .complete, events: events, actions: 2, observations: 7)
    }

    @Test func successfulRunSeparatesClockOrigins() throws {
        let receipt = RunReceipt(sample())
        #expect(receipt.durationMS == 55)
        #expect(receipt.firstDispatchMS == 25)
        #expect(receipt.firstVerifiedMS == 10)
        #expect(receipt.verifiedGoals == 2)
        #expect(receipt.goals.count == 2)
        let first = try #require(receipt.goals.first)
        #expect(first.firstDispatchMS == nil)
        #expect(first.actions == 0)
        #expect(first.durationMS == 9)
        let last = try #require(receipt.goals.last)
        #expect(last.phase == .verified)
        #expect(last.firstDispatchMS == 14)
        #expect(last.actions == 2)
        #expect(last.waitingMS == 23)
        #expect(last.durationMS == 39)
    }

    @Test func encodingContainsOnlyReviewedFields() throws {
        let receipt = RunReceipt(sample())
        let data = try JSONEncoder().encode(receipt)
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(json.keys) == [
            "version", "id", "phase", "actions", "observations", "timeline",
            "dispatchCertainty", "timing"
        ])
        #expect(json["version"] as? Int == ReceiptSchema.current)
        #expect(json["dispatchCertainty"] as? String == DispatchCertainty.observedEffect.rawValue)
        let timeline = try #require(json["timeline"] as? [[String: Any]])
        #expect(timeline.count == receipt.timeline.count)
        for event in timeline {
            #expect(Set(event.keys) == ["index", "phase", "milliseconds"])
        }
        for secret in ["privateDraft", "नाम", "example.org", "secret"] {
            #expect(!String(decoding: data, as: UTF8.self).contains(secret))
            #expect(!receipt.summary.contains(secret))
        }
        #expect(try JSONDecoder().decode(RunReceipt.self, from: data) == receipt)
    }

    @Test func cancellationBeforeDispatchDoesNotCountAnAction() {
        let id = UUID()
        let events = [Phase.observing, .dispatching, .uncertain].map {
            Event(run: id, index: 1, phase: $0, detail: "", milliseconds: 0)
        }
        let receipt = RunReceipt(Run(id: id, phase: .uncertain, events: events, actions: 0, observations: 1))
        #expect(receipt.firstDispatchMS == nil)
        #expect(receipt.goals.first?.actions == 0)
        #expect(receipt.goals.first?.phase == .uncertain)
        #expect(receipt.firstVerifiedMS == nil)
        #expect(receipt.summary == "0 ms total")
    }

    @Test @MainActor func blockedAdmissionHasNoGoalTiming() async {
        let run = await ExecutionEngine().execute([])
        let receipt = RunReceipt(run)
        #expect(receipt.phase == .blocked)
        #expect(receipt.goals.isEmpty)
        #expect(receipt.verifiedGoals == 0)
        #expect(receipt.firstDispatchMS == nil)
    }

    @Test func neverBlendDifferentRuns() {
        let run = sample()
        let foreign = Event(run: UUID(), index: 3, phase: .verified, detail: "", milliseconds: 999)
        let mixed = Run(id: run.id, phase: run.phase, events: run.events + [foreign],
                        actions: run.actions, observations: run.observations)
        #expect(RunReceipt(mixed) == RunReceipt(run))
    }
}
