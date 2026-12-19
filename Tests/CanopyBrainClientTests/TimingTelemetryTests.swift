import CanopyBrainClient
import Foundation
import Testing

@Suite struct TimingTelemetryTests {
    private func refNearestRank(_ values: [Double], percentile: Double) -> Double {
        let sorted = values.sorted()
        let rank = max(1, min(sorted.count, Int(ceil((percentile / 100.0) * Double(sorted.count)))))
        return sorted[rank - 1]
    }

    @Test func emptyAggregatorInventsNoProvidersOrTimings() {
        let agg = TelemetryAggregator()
        #expect(agg.attempts.isEmpty)
        #expect(agg.clockSamples().isEmpty)
        #expect(agg.providerHealth().isEmpty)
        #expect(agg.failedCount == 0)
        #expect(agg.anomalyCount == 0)

        let emptySample = TelemetryClockSample(
            label: "Admission → Snapshot Ready",
            route: "none",
            p50Ms: nil,
            p95Ms: nil,
            sampleCount: 0,
            missingCount: 0
        )
        #expect(!emptySample.hasMeasurements)
        #expect(emptySample.displaySummary == "No measurements")
        #expect(emptySample.withinBudget == nil)
    }

    @Test func deterministic50_250_1000MsPercentilesMatchReferenceWithin1Ms() {
        var agg = TelemetryAggregator()
        let durations = [50.0, 250.0, 1000.0]

        for (index, dur) in durations.enumerated() {
            let attemptID = "att_\(index + 1)"
            let events = [
                TelemetryTimingEvent(goalID: "g_\(index + 1)", revision: 1, attemptID: attemptID, boundary: .admission, monotonicMs: 0, route: "planner:test", ok: true),
                TelemetryTimingEvent(goalID: "g_\(index + 1)", revision: 1, attemptID: attemptID, boundary: .snapshotReadiness, monotonicMs: 0, route: "planner:test", ok: true),
                TelemetryTimingEvent(goalID: "g_\(index + 1)", revision: 1, attemptID: attemptID, boundary: .nativeCommit, monotonicMs: 0, route: "planner:test", ok: true),
                TelemetryTimingEvent(goalID: "g_\(index + 1)", revision: 1, attemptID: attemptID, boundary: .observedEffect, monotonicMs: dur, route: "planner:test", ok: true),
                TelemetryTimingEvent(goalID: "g_\(index + 1)", revision: 1, attemptID: attemptID, boundary: .visibleResponse, monotonicMs: dur, route: "planner:test", ok: true)
            ]
            agg.ingestEvents(events)
        }

        let samples = agg.clockSamples()
        let observed = try! #require(samples.first(where: { $0.label == "Native Commit → Observed Effect" }))
        let refP50 = refNearestRank(durations, percentile: 50)
        let refP95 = refNearestRank(durations, percentile: 95)

        #expect(observed.sampleCount == 3)
        #expect(observed.missingCount == 0)
        #expect(observed.route == "planner:test")
        #expect(observed.coldCount == 1)
        #expect(observed.warmCount == 2)
        #expect(observed.coldP50Ms == 50.0)
        #expect(observed.warmP50Ms == 250.0)
        #expect(abs((observed.p50Ms ?? -999) - refP50) <= 1.0)
        #expect(abs((observed.p95Ms ?? -999) - refP95) <= 1.0)
    }

    @Test func missingNilDistinguishedFromMeasuredZero() {
        #expect(TelemetrySpanMath.nearestRankPercentile([nil, nil], percentile: 50) == nil)
        #expect(TelemetrySpanMath.nearestRankPercentile([nil, 0.0], percentile: 50) == 0.0)
        #expect(TelemetrySpanMath.nearestRankPercentile([nil, 50.0, 250.0], percentile: 50) == 50.0)

        var agg = TelemetryAggregator()
        agg.ingestAttempt(TelemetryAttemptRecord(
            goalID: "g1", revision: 1, attemptID: "a1", route: "instant",
            provider: "instant:local", coldStart: true, ok: true,
            events: [
                TelemetryTimingEvent(goalID: "g1", revision: 1, attemptID: "a1", boundary: .admission, monotonicMs: 10, route: "instant"),
                TelemetryTimingEvent(goalID: "g1", revision: 1, attemptID: "a1", boundary: .snapshotReadiness, monotonicMs: 10, route: "instant")
            ]
        ))
        agg.ingestAttempt(TelemetryAttemptRecord(
            goalID: "g2", revision: 1, attemptID: "a2", route: "instant",
            provider: "instant:local", coldStart: false, ok: false, failedReason: "unavailable",
            events: [
                TelemetryTimingEvent(goalID: "g2", revision: 1, attemptID: "a2", boundary: .admission, monotonicMs: 20, route: "instant")
            ]
        ))

        let snap = try! #require(agg.clockSamples().first(where: { $0.label == "Admission → Snapshot Ready" }))
        #expect(snap.sampleCount == 1)
        #expect(snap.missingCount == 1)
        #expect(snap.p50Ms == 0.0)
        #expect(agg.failedCount == 1)
    }

    @Test func overlappingIntervalsAreNeverDoubleCounted() {
        let intervals = [
            TelemetryInterval(startMs: 0, endMs: 100, clockOrigin: "brain.monotonic"),
            TelemetryInterval(startMs: 50, endMs: 250, clockOrigin: "brain.monotonic"),
            TelemetryInterval(startMs: 300, endMs: 400, clockOrigin: "brain.monotonic")
        ]
        #expect(TelemetrySpanMath.nonOverlappingTotalMs(intervals, clockOrigin: "brain.monotonic") == 350.0)
        #expect(TelemetrySpanMath.nonOverlappingTotalMs([
            TelemetryInterval(startMs: 200, endMs: 100, clockOrigin: "brain.monotonic")
        ], clockOrigin: "brain.monotonic") == nil)
    }

    @Test func outOfOrderEventsAndClockOriginMismatch() {
        var agg = TelemetryAggregator()
        agg.ingestEvents([
            // Out-of-order delivery: observed_effect delivered before native_commit.
            TelemetryTimingEvent(goalID: "g_ooo", revision: 1, attemptID: "a1", boundary: .observedEffect, monotonicMs: 300, route: "planner:local"),
            TelemetryTimingEvent(goalID: "g_ooo", revision: 1, attemptID: "a1", boundary: .nativeCommit, monotonicMs: 50, route: "planner:local"),
            // Inverted monotonic timestamps.
            TelemetryTimingEvent(goalID: "g_inv", revision: 2, attemptID: "a1", boundary: .nativeCommit, monotonicMs: 400, route: "planner:local"),
            TelemetryTimingEvent(goalID: "g_inv", revision: 2, attemptID: "a1", boundary: .observedEffect, monotonicMs: 350, route: "planner:local"),
            // Clock origin mismatch.
            TelemetryTimingEvent(goalID: "g_clk", revision: 3, attemptID: "a1", boundary: .admission, clockOrigin: "brain.monotonic", monotonicMs: 10, route: "planner:cloud"),
            TelemetryTimingEvent(goalID: "g_clk", revision: 3, attemptID: "a1", boundary: .firstModelOutput, clockOrigin: "provider.remote", monotonicMs: 999, route: "planner:cloud")
        ])

        let byGoal = Dictionary(uniqueKeysWithValues: agg.attempts.map { ($0.goalID, $0) })
        #expect(byGoal["g_ooo"]?.spansMs["observed_effect_ms"] == 250.0)
        #expect(byGoal["g_ooo"]?.anomalies.isEmpty == true)

        #expect((byGoal["g_inv"]?.spansMs["observed_effect_ms"] ?? nil) == nil)
        #expect(byGoal["g_inv"]?.anomalies.contains(where: { $0.contains("out_of_order") }) == true)

        #expect((byGoal["g_clk"]?.spansMs["first_output_ms"] ?? nil) == nil)
        #expect(byGoal["g_clk"]?.anomalies.contains(where: { $0.contains("clock_origin_mismatch") }) == true)
        #expect(byGoal["g_clk"]?.externalIntervals.contains(where: { $0.clockOrigin == "provider.remote" }) == true)
    }

    @Test func providerHealthWithMissingLatencyShowsNoMeasurements() {
        let provider = TelemetryProviderHealth(
            id: "test:failed",
            name: "test:failed",
            tier: "Observed",
            route: "planner:test",
            circuitOpen: true,
            latencyMs: nil,
            sampleCount: 0,
            missingCount: 1
        )
        #expect(provider.displayLatency == "No measurements")
    }
}
