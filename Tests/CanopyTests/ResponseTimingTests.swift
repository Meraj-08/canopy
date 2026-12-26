import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct ResponseTimingTests {
    @MainActor private final class Bench {
        var now = 1000.0
        var commits: [@MainActor () -> Void] = []
        lazy var timing = ResponseTiming(clock: { [unowned self] in now },
                                         afterCommit: { [unowned self] in commits.append($0) })

        func commit() {
            let waiting = commits
            commits = []
            waiting.forEach { $0() }
        }

        func sample(_ metric: ResponseTiming.Metric) -> TelemetryClockSample? {
            timing.samples().first { $0.label == metric.label }
        }
    }

    @Test func measuresEachMomentFromTheRequest() throws {
        let bench = Bench()
        bench.timing.begin(at: 990)
        bench.now = 1100
        bench.commit()
        bench.now = 1500
        bench.timing.acted(kind: "scroll", verified: false) // Sent, but nothing proved it.
        bench.timing.acted(kind: "type", verified: true)    // Not reversible.
        bench.now = 2000
        bench.timing.acted(kind: "scroll", verified: true)
        bench.now = 2600
        bench.timing.acted(kind: "open", verified: true)    // Only the first counts.
        bench.now = 3990
        bench.timing.finish(answered: true)
        #expect(bench.sample(.firstFeedback)?.p50Ms == 110)
        #expect(bench.sample(.firstFeedback)?.withinBudget == true)
        #expect(bench.sample(.firstAction)?.p50Ms == 1010)
        #expect(bench.sample(.firstAction)?.withinBudget == true)
        #expect(bench.sample(.response)?.p50Ms == 3000)
        #expect(bench.sample(.response)?.withinBudget == nil)
        #expect(bench.sample(.takeover) == nil)
    }

    @Test func missingIsNeverZeroAndAStoppedTaskHasNoResponse() throws {
        let bench = Bench()
        bench.timing.begin()
        bench.timing.finish(answered: false)
        bench.commit() // Too late: that task is over.
        for metric in [ResponseTiming.Metric.firstFeedback, .firstAction, .response] {
            let sample = try #require(bench.sample(metric))
            #expect(sample.p50Ms == nil && sample.sampleCount == 0 && sample.missingCount == 1)
            #expect(sample.withinBudget == nil && sample.plainText == "Not measured (1)")
        }
        bench.timing.finish(answered: true) // Nothing is running.
        #expect(bench.sample(.response)?.missingCount == 1)
    }

    @Test func aMissedTargetSaysSo() throws {
        let bench = Bench()
        bench.timing.begin()
        bench.now += 201
        bench.commit()
        bench.timing.finish(answered: true)
        let sample = try #require(bench.sample(.firstFeedback))
        #expect(sample.withinBudget == false)
        #expect(sample.plainText == "201 ms typical, 201 ms slowest 5% · target 200 ms, missed · 1 measured")
    }

    @Test func takeoverRunsFromTheInputEventToTheScreen() throws {
        let bench = Bench()
        bench.timing.takenOver(inputMs: 960)
        bench.now = 1005
        bench.commit()
        #expect(bench.sample(.takeover)?.p50Ms == 45)
        bench.timing.takenOver(inputMs: 9_000) // A stamp from the future proves nothing.
        bench.commit()
        #expect(bench.sample(.takeover)?.sampleCount == 1 && bench.sample(.takeover)?.missingCount == 1)
    }

    @Test func keepsOnlyRecentNumbersAndClearsWithHistory() throws {
        let center = NotificationCenter()
        var now = 0.0
        let timing = ResponseTiming(clock: { now }, afterCommit: { _ in }, center: center)
        for _ in 0..<(ResponseTiming.limit + 5) {
            timing.begin()
            now += 1
            timing.finish(answered: true)
        }
        #expect(timing.samples().first { $0.label == ResponseTiming.Metric.response.label }?.sampleCount == ResponseTiming.limit)
        center.post(name: .runHistoryCleared, object: nil)
        #expect(timing.samples().isEmpty)
    }

    @Test func theDetectorAndTheTimerShareOneClock() {
        let detector = Double(HumanTakeoverDetector.monotonicMs())
        #expect(abs(ResponseTiming.uptimeMs() - detector) < 1000)
    }

    /// A real task through the real session: a stop is recorded, with no invented total.
    @Test func theSessionRecordsATask() throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(domain)
        defer {
            defaults.removePersistentDomain(forName: domain)
            try? FileManager.default.removeItem(at: file)
        }
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(fileURL: file))
        session.setHUDVisible(true)
        #expect(session.sendCommand("Read the opening hours", mode: .dryRun))
        #expect(session.responseTiming.samples().isEmpty)
        session.emergencyStop(reason: "Stopped")
        let samples = session.responseTiming.samples()
        #expect(samples.first { $0.label == ResponseTiming.Metric.response.label }?.missingCount == 1)
    }

    @Test func measuresTimeToFirstReversibleActionFromSpeechStart() throws {
        let bench = Bench()
        bench.now = 500
        bench.timing.speechStarted()
        bench.now = 650
        bench.timing.acted(kind: "type", verified: true) // Non-reversible does not count.
        bench.now = 740
        bench.timing.acted(kind: "open", verified: true) // Reversible counts from speech start.
        bench.timing.finishSpeechUtterance()
        let sample = try #require(bench.sample(.firstReversibleFromSpeech))
        #expect(sample.p50Ms == 240)
        #expect(sample.sampleCount == 1)
        #expect(sample.missingCount == 0)

        // Stopped utterance with no verified reversible action stays missing, never zero.
        bench.now = 1000
        bench.timing.speechStarted()
        bench.timing.finishSpeechUtterance()
        let updated = try #require(bench.sample(.firstReversibleFromSpeech))
        #expect(updated.sampleCount == 1)
        #expect(updated.missingCount == 1)
    }
}
