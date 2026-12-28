@testable import CanopyBrainClient
import CoreGraphics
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

    @Test func productionTimingLedgerEnforcesSingleClockBoundsAndStrictTargets() throws {
        let stopAck = BoundedTimingMetricSpec(
            key: "stop_ack",
            label: "Stop (input → acknowledged)",
            stage: .inputToAcknowledgement,
            budgetMs: 150,
            strictBudget: true
        )
        let firstFeedback = BoundedTimingMetricSpec(
            key: "first_feedback",
            label: "First visible feedback (input → presented)",
            stage: .inputToPresentation,
            budgetMs: 300,
            strictBudget: true
        )
        var ledger = ProductionTimingLedger(capacity: 3, metrics: [stopAck, firstFeedback])

        // Empty state reports explicit zero-measurement provenance without inventing numbers.
        let empty = try #require(ledger.sample(for: stopAck.key, includeEmpty: true))
        #expect(!empty.hasMeasurements)
        #expect(empty.p50Ms == nil && empty.p95Ms == nil && empty.withinBudget == nil)
        #expect(empty.diagnosticSummary == "No measurements · n=0")

        // Deterministic samples + strict <150ms boundary check (149.9 met, 150.0 missed).
        #expect(ledger.recordSpan(metric: stopAck.key, startMs: 1000, endMs: 1050) == 50.0)
        #expect(ledger.recordSpan(metric: stopAck.key, startMs: 2000, endMs: 2149.9) == 149.9)
        let met = try #require(ledger.sample(for: stopAck.key))
        #expect(met.p50Ms == 50.0)
        #expect(met.p95Ms == 149.9)
        #expect(met.withinBudget == true)
        #expect(met.sampleCount == 2 && met.missingCount == 0)
        #expect(met.diagnosticSummary.contains("p95 149.9 ms"))
        #expect(met.diagnosticSummary.contains("target <150 ms (met)"))
        #expect(met.diagnosticSummary.contains("n=2"))

        // Adding exact 150.0 ms misses strict <150 ms target.
        #expect(ledger.recordSpan(metric: stopAck.key, startMs: 3000, endMs: 3150.0) == 150.0)
        let missed = try #require(ledger.sample(for: stopAck.key))
        #expect(missed.p95Ms == 150.0)
        #expect(missed.withinBudget == false)
        #expect(missed.diagnosticSummary.contains("target <150 ms (missed)"))

        // Bounded ring eviction drops oldest entry when capacity (3) is exceeded.
        #expect(ledger.recordSpan(metric: stopAck.key, startMs: 4000, endMs: 4040.0) == 40.0)
        let bounded = try #require(ledger.sample(for: stopAck.key))
        #expect(bounded.sampleCount == 3)
        #expect(bounded.p50Ms == 149.9)
        #expect(bounded.p95Ms == 150.0)

        // Mixed clock origin, inverted timestamps, and non-finite inputs stay missing, never 0.
        #expect(ledger.recordSpan(metric: firstFeedback.key, startMs: 100, endMs: 200, startClockOrigin: "wall.clock") == nil)
        #expect(ledger.recordSpan(metric: firstFeedback.key, startMs: 500, endMs: 400) == nil)
        #expect(ledger.recordSpan(metric: firstFeedback.key, startMs: .nan, endMs: 500) == nil)
        #expect(ledger.clockMismatchCount == 1)
        #expect(ledger.outOfOrderCount == 1)

        let missingOnly = try #require(ledger.sample(for: firstFeedback.key))
        #expect(!missingOnly.hasMeasurements)
        #expect(missingOnly.p50Ms == nil && missingOnly.p95Ms == nil && missingOnly.withinBudget == nil)
        #expect(missingOnly.sampleCount == 0 && missingOnly.missingCount == 3)
        #expect(missingOnly.diagnosticSummary == "No measurements · n=0 · missing=3")

        // Adding deterministic valid samples alongside missing data preserves both counts.
        #expect(ledger.recordSpan(metric: firstFeedback.key, startMs: 1000, endMs: 1299.5) == 299.5)
        let mixed = try #require(ledger.sample(for: firstFeedback.key))
        #expect(mixed.sampleCount == 1 && mixed.missingCount == 2) // bounded to 3
        #expect(mixed.p95Ms == 299.5 && mixed.withinBudget == true)
        #expect(mixed.diagnosticSummary.contains("target <300 ms (met)"))
        #expect(mixed.diagnosticSummary.contains("n=1 · missing=2"))
    }

    @Test func doubleEscapeEventTimestampValidationNeverMixesWallClock() {
        let nowMs = 50_000.0
        #expect(LiveCGEventDriver.validatedEventInputMs(eventTimestampSeconds: 49.95, nowMs: nowMs) == 49_950.0)
        // Future or wall-clock-scale timestamps (> nowMs) and non-positive values return nil instead of inventing handler time.
        #expect(LiveCGEventDriver.validatedEventInputMs(eventTimestampSeconds: 1_766_200_000, nowMs: nowMs) == nil)
        #expect(LiveCGEventDriver.validatedEventInputMs(eventTimestampSeconds: 0, nowMs: nowMs) == nil)
        #expect(LiveCGEventDriver.validatedEventInputMs(eventTimestampSeconds: .nan, nowMs: nowMs) == nil)
    }

    @Test func lateDeliveredPointerOrKeyDoesNotShortenClaimInputQuietWait() throws {
        let detector = HumanTakeoverDetector(
            probe: TouchProbe(
                frontmostPID: { 99 },
                windows: {
                    [[
                        kCGWindowOwnerPID as String: NSNumber(value: 99),
                        kCGWindowLayer as String: NSNumber(value: 0),
                        kCGWindowBounds as String: [
                            "X": 0.0, "Y": 0.0, "Width": 500.0, "Height": 500.0
                        ]
                    ]]
                }
            ),
            onTakeover: { _ in }
        )
        detector.arm()
        detector.watch(.app(42))

        // Event timestamp is 500 ms earlier than delivery; quiet wait must run from delivery time (5000), not event time (4500).
        let click = try #require(CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseDown,
            mouseCursorPosition: CGPoint(x: 20, y: 20),
            mouseButton: .left
        ))
        click.timestamp = 4_500 * 1_000_000
        detector.receive(.leftMouseDown, click, deliveredMs: 5_000)

        // Release mouse outside target so pressElsewhere clears, then verify quiet window uses deliveredMs.
        let up = try #require(CGEvent(
            mouseEventSource: nil,
            mouseType: .leftMouseUp,
            mouseCursorPosition: CGPoint(x: 20, y: 20),
            mouseButton: .left
        ))
        up.timestamp = 4_510 * 1_000_000
        detector.receive(.leftMouseUp, up, deliveredMs: 5_005)

        // At 5100 ms: 600 ms since event time, but only 95 ms since delivery -> must NOT claim input yet.
        #expect(!detector.claimInput(quietMs: 300, nowMs: 5_100))
        // At 5305 ms: 300 ms since delivery -> may now claim input.
        #expect(detector.claimInput(quietMs: 300, nowMs: 5_305))

        // Same guarantee for late-delivered key presses in another app.
        detector.watch(.app(42))
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        key.timestamp = 5_500 * 1_000_000
        detector.receive(.keyDown, key, deliveredMs: 6_000)
        #expect(!detector.claimInput(quietMs: 300, nowMs: 6_100))
        #expect(detector.claimInput(quietMs: 300, nowMs: 6_300))
    }

    @Test func escapeTwiceUsesDeliveredMsEvenWhenSecondEventTimestampPrecedesFirstDelivery() throws {
        let detector = HumanTakeoverDetector { _ in }
        // First Escape has timestamp == 0 (falls back to deliveredMs = 1000).
        let first = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        first.timestamp = 0
        detector.receive(.keyDown, first, deliveredMs: 1_000)
        #expect(detector.recentTakeoverEvents.isEmpty)

        // Second Escape arrives at deliveredMs = 1050, with hardware timestamp 990 ms (< 1000 ms).
        // Esc×2 decision must use deliveredMs (1050 - 1000 = 50 ms <= 600 ms), while carrying event time (990 ms).
        let second = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 53, keyDown: true))
        second.timestamp = 990 * 1_000_000
        detector.receive(.keyDown, second, deliveredMs: 1_050)

        let event = try #require(detector.recentTakeoverEvents.last)
        #expect(event.kind == .doubleEscape)
        #expect(event.timestampMs == 990)
    }
}
