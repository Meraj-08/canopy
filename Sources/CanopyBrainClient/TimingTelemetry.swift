import Foundation

/// Canonical timing boundaries matching the Python `canopy_brain.telemetry` contract.
public enum TimingBoundary: String, CaseIterable, Codable, Sendable {
    case speechStart = "speech_start"
    case admission
    case snapshotReadiness = "snapshot_readiness"
    case firstModelOutput = "first_model_output"
    case proposalCompletion = "proposal_completion"
    case localAuthorization = "local_authorization"
    case nativeCommit = "native_commit"
    case observedEffect = "observed_effect"
    case firstReversibleAction = "first_reversible_action"
    case visibleResponse = "visible_response"
}

/// Canonical sequential boundary span definitions on a single monotonic clock.
public struct TimingSpanDefinition: Sendable, Equatable {
    public let key: String
    public let label: String
    public let start: TimingBoundary
    public let end: TimingBoundary
    public let budgetMs: Double?

    public init(key: String, label: String, start: TimingBoundary, end: TimingBoundary, budgetMs: Double? = nil) {
        self.key = key
        self.label = label
        self.start = start
        self.end = end
        self.budgetMs = budgetMs
    }

    public static let canonical: [TimingSpanDefinition] = [
        TimingSpanDefinition(key: "snapshot_ms", label: "Admission → Snapshot Ready", start: .admission, end: .snapshotReadiness),
        TimingSpanDefinition(key: "first_output_ms", label: "Snapshot → First Model Output", start: .snapshotReadiness, end: .firstModelOutput),
        TimingSpanDefinition(key: "proposal_ms", label: "First Output → Proposal Complete", start: .firstModelOutput, end: .proposalCompletion),
        TimingSpanDefinition(key: "authorization_ms", label: "Proposal → Local Authorization", start: .proposalCompletion, end: .localAuthorization),
        TimingSpanDefinition(key: "commit_ms", label: "Authorization → Native Commit", start: .localAuthorization, end: .nativeCommit),
        TimingSpanDefinition(key: "observed_effect_ms", label: "Native Commit → Observed Effect", start: .nativeCommit, end: .observedEffect),
        TimingSpanDefinition(key: "visible_response_ms", label: "Observed Effect → Visible Response", start: .observedEffect, end: .visibleResponse)
    ]
}

/// Single monotonic boundary timestamp tied to a goal, revision, and attempt.
public struct TelemetryTimingEvent: Codable, Sendable, Equatable {
    public let goalID: String
    public let revision: Int
    public let attemptID: String
    public let boundary: TimingBoundary
    public let clockOrigin: String
    public let monotonicMs: Double
    public let route: String
    public let coldStart: Bool?
    public let ok: Bool?
    public let detail: String

    public init(
        goalID: String,
        revision: Int,
        attemptID: String,
        boundary: TimingBoundary,
        clockOrigin: String = "brain.monotonic",
        monotonicMs: Double,
        route: String = "unknown",
        coldStart: Bool? = nil,
        ok: Bool? = nil,
        detail: String = ""
    ) {
        self.goalID = goalID
        self.revision = revision
        self.attemptID = attemptID
        self.boundary = boundary
        self.clockOrigin = clockOrigin
        self.monotonicMs = monotonicMs
        self.route = route
        self.coldStart = coldStart
        self.ok = ok
        self.detail = detail
    }
}

/// A duration interval bound to a single clock origin.
public struct TelemetryInterval: Codable, Sendable, Equatable {
    public let startMs: Double
    public let endMs: Double
    public let clockOrigin: String

    public init(startMs: Double, endMs: Double, clockOrigin: String) {
        self.startMs = startMs
        self.endMs = endMs
        self.clockOrigin = clockOrigin
    }
}

/// External interval reported on a different clock origin (never summed with primary clock spans).
public struct TelemetryExternalInterval: Codable, Sendable, Equatable {
    public let name: String
    public let clockOrigin: String
    public let durationMs: Double?
    public let detail: String

    public init(name: String, clockOrigin: String, durationMs: Double?, detail: String = "") {
        self.name = name
        self.clockOrigin = clockOrigin
        self.durationMs = durationMs
        self.detail = detail
    }
}

/// Pure math helpers enforcing missing-vs-zero semantics, single-clock subtraction,
/// non-overlapping interval union totals, and nearest-rank percentiles.
public enum TelemetrySpanMath {
    private static func roundedMs(_ value: Double) -> Double {
        (value * 100.0).rounded() / 100.0
    }

    /// Nearest-rank percentile over measured finite values only.
    /// Returns `nil` (never `0`) when no valid measurements exist.
    public static func nearestRankPercentile(_ values: [Double?], percentile: Double) -> Double? {
        let valid = values.compactMap { value -> Double? in
            guard let value, value.isFinite else { return nil }
            return value
        }.sorted()
        guard !valid.isEmpty else { return nil }
        if percentile <= 0 { return roundedMs(valid[0]) }
        if percentile >= 100 { return roundedMs(valid[valid.count - 1]) }
        let rawRank = Int(ceil((percentile / 100.0) * Double(valid.count)))
        let index = max(0, min(valid.count - 1, rawRank - 1))
        return roundedMs(valid[index])
    }

    /// Merges overlapping intervals on a single clock origin and sums their union length.
    /// Inverted (`endMs < startMs`), non-finite, or mismatched-clock intervals are ignored.
    public static func nonOverlappingTotalMs(_ intervals: [TelemetryInterval], clockOrigin: String) -> Double? {
        let valid = intervals.compactMap { interval -> (Double, Double)? in
            guard interval.clockOrigin == clockOrigin,
                  interval.startMs.isFinite,
                  interval.endMs.isFinite,
                  interval.endMs >= interval.startMs else {
                return nil
            }
            return (interval.startMs, interval.endMs)
        }.sorted { lhs, rhs in
            lhs.0 == rhs.0 ? lhs.1 < rhs.1 : lhs.0 < rhs.0
        }
        guard let first = valid.first else { return nil }
        var mergedStart = first.0
        var mergedEnd = first.1
        var total = 0.0
        for (start, end) in valid.dropFirst() {
            if start <= mergedEnd {
                if end > mergedEnd { mergedEnd = end }
            } else {
                total += mergedEnd - mergedStart
                mergedStart = start
                mergedEnd = end
            }
        }
        total += mergedEnd - mergedStart
        return roundedMs(total)
    }

    /// Computes a boundary span duration on a single clock origin.
    public static func spanDurationMs(
        start: TelemetryTimingEvent?,
        end: TelemetryTimingEvent?
    ) -> (durationMs: Double?, anomaly: String?) {
        guard let start, let end else { return (nil, "missing") }
        guard start.clockOrigin == end.clockOrigin else { return (nil, "clock_origin_mismatch") }
        guard start.monotonicMs.isFinite, end.monotonicMs.isFinite else { return (nil, "missing") }
        guard end.monotonicMs >= start.monotonicMs else { return (nil, "out_of_order") }
        return (roundedMs(end.monotonicMs - start.monotonicMs), nil)
    }
}

/// Complete trace record for one `(goalID, revision, attemptID)` attempt.
public struct TelemetryAttemptRecord: Sendable, Equatable {
    public let goalID: String
    public let revision: Int
    public let attemptID: String
    public let clockOrigin: String
    public let route: String
    public let provider: String?
    public let coldStart: Bool
    public let ok: Bool
    public let failedReason: String?
    public let events: [TelemetryTimingEvent]
    public let externalIntervals: [TelemetryExternalInterval]
    public let spansMs: [String: Double?]
    public let anomalies: [String]
    public let endToEndMs: Double?
    public let speechToFirstReversibleActionMs: Double?

    public init(
        goalID: String,
        revision: Int,
        attemptID: String,
        clockOrigin: String = "brain.monotonic",
        route: String,
        provider: String? = nil,
        coldStart: Bool = false,
        ok: Bool = true,
        failedReason: String? = nil,
        events: [TelemetryTimingEvent],
        externalIntervals: [TelemetryExternalInterval] = []
    ) {
        self.goalID = goalID
        self.revision = revision
        self.attemptID = attemptID
        self.clockOrigin = clockOrigin
        self.route = route
        self.provider = provider
        self.coldStart = coldStart
        self.ok = ok
        self.failedReason = failedReason
        self.events = events

        var byBoundary: [TimingBoundary: TelemetryTimingEvent] = [:]
        var recordedAnomalies: [String] = []
        var extraIntervals = externalIntervals

        func addAnomaly(_ tag: String) {
            if !recordedAnomalies.contains(tag) {
                recordedAnomalies.append(tag)
            }
        }

        for event in events {
            if event.clockOrigin != clockOrigin {
                addAnomaly("clock_origin_mismatch:\(event.boundary.rawValue):\(event.clockOrigin)")
                extraIntervals.append(
                    TelemetryExternalInterval(
                        name: "boundary:\(event.boundary.rawValue)",
                        clockOrigin: event.clockOrigin,
                        durationMs: nil,
                        detail: event.detail.isEmpty ? "different_clock_origin" : event.detail
                    )
                )
                continue
            }
            if let existing = byBoundary[event.boundary] {
                if event.monotonicMs < existing.monotonicMs {
                    addAnomaly("out_of_order_duplicate:\(event.boundary.rawValue)")
                }
                continue
            }
            byBoundary[event.boundary] = event
        }

        // Flag sequence inversions among observed boundaries in canonical order.
        let ordered = TimingBoundary.allCases.compactMap { byBoundary[$0] }
        if ordered.count >= 2 {
            for idx in 1..<ordered.count {
                let prev = ordered[idx - 1]
                let curr = ordered[idx]
                if curr.monotonicMs < prev.monotonicMs {
                    addAnomaly("out_of_order:\(prev.boundary.rawValue)->\(curr.boundary.rawValue)")
                }
            }
        }

        var computedSpans: [String: Double?] = [:]
        var primaryIntervals: [TelemetryInterval] = []
        for def in TimingSpanDefinition.canonical {
            let result = TelemetrySpanMath.spanDurationMs(start: byBoundary[def.start], end: byBoundary[def.end])
            computedSpans[def.key] = result.durationMs
            if result.anomaly == "out_of_order" || result.anomaly == "clock_origin_mismatch" {
                addAnomaly("\(result.anomaly!):\(def.key)")
            }
            if let s = byBoundary[def.start], let e = byBoundary[def.end],
               s.clockOrigin == clockOrigin, e.clockOrigin == clockOrigin,
               e.monotonicMs >= s.monotonicMs {
                primaryIntervals.append(TelemetryInterval(startMs: s.monotonicMs, endMs: e.monotonicMs, clockOrigin: clockOrigin))
            }
        }

        // Sparse-boundary fallback when canonical adjacent pairs are missing (e.g. admission -> observed_effect).
        let admissionOrdered = ordered.filter {
            $0.boundary != .speechStart && $0.boundary != .firstReversibleAction
        }
        if primaryIntervals.isEmpty && admissionOrdered.count >= 2 {
            for idx in 1..<admissionOrdered.count {
                let prev = admissionOrdered[idx - 1]
                let curr = admissionOrdered[idx]
                if curr.monotonicMs >= prev.monotonicMs {
                    primaryIntervals.append(TelemetryInterval(startMs: prev.monotonicMs, endMs: curr.monotonicMs, clockOrigin: clockOrigin))
                }
            }
        }

        self.externalIntervals = extraIntervals
        self.spansMs = computedSpans
        self.anomalies = recordedAnomalies
        self.endToEndMs = TelemetrySpanMath.nonOverlappingTotalMs(primaryIntervals, clockOrigin: clockOrigin)
        let reversibleSpan = TelemetrySpanMath.spanDurationMs(
            start: byBoundary[.speechStart],
            end: byBoundary[.firstReversibleAction] ?? byBoundary[.observedEffect]
        )
        self.speechToFirstReversibleActionMs = byBoundary[.firstReversibleAction] != nil ? reversibleSpan.durationMs : nil
    }
}

/// Distinguishes the exact boundary pair a sample measures so acknowledgement
/// is never presented as display-sync presentation.
public enum TelemetryTimingStage: String, Codable, Sendable, Equatable {
    case inputToAcknowledgement = "input_to_acknowledgement"
    case inputToPresentation = "input_to_presentation"
    case inputToAction = "input_to_action"
    case endToEnd = "end_to_end"

    public var title: String {
        switch self {
        case .inputToAcknowledgement: "Input → Acknowledgement"
        case .inputToPresentation: "Input → Display Sync"
        case .inputToAction: "Input → Verified Action"
        case .endToEnd: "End-to-End"
        }
    }
}

/// Displayed latency statistic with full provenance. Missing statistics stay `nil`.
public struct TelemetryClockSample: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let label: String
    public let route: String
    public let p50Ms: Double?
    public let p95Ms: Double?
    public let budgetMs: Double?
    public let strictBudget: Bool
    public let stage: TelemetryTimingStage?
    public let clockOrigin: String?
    public let sampleCount: Int
    public let missingCount: Int
    public let coldCount: Int
    public let warmCount: Int
    public let coldP50Ms: Double?
    public let warmP50Ms: Double?

    public init(
        label: String,
        route: String,
        p50Ms: Double?,
        p95Ms: Double?,
        budgetMs: Double? = nil,
        strictBudget: Bool = false,
        stage: TelemetryTimingStage? = nil,
        clockOrigin: String? = nil,
        sampleCount: Int,
        missingCount: Int = 0,
        coldCount: Int = 0,
        warmCount: Int = 0,
        coldP50Ms: Double? = nil,
        warmP50Ms: Double? = nil
    ) {
        self.label = label
        self.route = route
        self.p50Ms = p50Ms
        self.p95Ms = p95Ms
        self.budgetMs = budgetMs
        self.strictBudget = strictBudget
        self.stage = stage
        self.clockOrigin = clockOrigin
        self.sampleCount = sampleCount
        self.missingCount = missingCount
        self.coldCount = coldCount
        self.warmCount = warmCount
        self.coldP50Ms = coldP50Ms
        self.warmP50Ms = warmP50Ms
    }

    public var hasMeasurements: Bool {
        sampleCount > 0 && (p50Ms != nil || p95Ms != nil)
    }

    public var withinBudget: Bool? {
        guard let p95Ms, let budgetMs else { return nil }
        return strictBudget ? p95Ms < budgetMs : p95Ms <= budgetMs
    }

    public var displaySummary: String {
        guard hasMeasurements, let p50Ms, let p95Ms else {
            return "No measurements"
        }
        return String(format: "p50 %.1fms · p95 %.1fms", p50Ms, p95Ms)
    }

    public var diagnosticSummary: String {
        guard hasMeasurements, let p50Ms, let p95Ms else {
            return missingCount > 0
                ? "No measurements · n=0 · missing=\(missingCount)"
                : "No measurements · n=0"
        }
        var parts = [
            String(format: "p95 %.1f ms", p95Ms),
            String(format: "p50 %.1f ms", p50Ms)
        ]
        if let budgetMs, let withinBudget {
            let op = strictBudget ? "<" : "≤"
            parts.append(String(format: "target %@%.0f ms (%@)", op, budgetMs, withinBudget ? "met" : "missed"))
        }
        parts.append("n=\(sampleCount)")
        if missingCount > 0 {
            parts.append("missing=\(missingCount)")
        }
        return parts.joined(separator: " · ")
    }

    public var provenanceSummary: String {
        var parts = ["route: \(route)", "n=\(sampleCount)"]
        if let stage { parts.append(stage.title) }
        if let clockOrigin { parts.append("clock: \(clockOrigin)") }
        if missingCount > 0 { parts.append("missing=\(missingCount)") }
        if coldCount > 0 || warmCount > 0 {
            parts.append("cold=\(coldCount)/warm=\(warmCount)")
        }
        return parts.joined(separator: " · ")
    }
}

/// Definition of a bounded, privacy-safe production timing metric.
public struct BoundedTimingMetricSpec: Sendable, Equatable, Hashable {
    public let key: String
    public let label: String
    public let stage: TelemetryTimingStage
    public let budgetMs: Double?
    public let strictBudget: Bool

    public init(
        key: String,
        label: String,
        stage: TelemetryTimingStage,
        budgetMs: Double? = nil,
        strictBudget: Bool = false
    ) {
        self.key = key
        self.label = label
        self.stage = stage
        self.budgetMs = budgetMs
        self.strictBudget = strictBudget
    }
}

/// Single-clock, bounded, content-free production timing ledger backed by `TelemetrySpanMath`.
/// Rejects cross-clock, non-finite, and inverted (`end < start`) intervals as missing (`nil`),
/// never clamping them to `0` and never mixing clock origins.
public struct ProductionTimingLedger: Sendable, Equatable {
    public static let macUptimeClockOrigin = "mac.uptime_monotonic"

    public let clockOrigin: String
    public let route: String
    public let capacity: Int
    public private(set) var clockMismatchCount: Int = 0
    public private(set) var outOfOrderCount: Int = 0
    private var specs: [String: BoundedTimingMetricSpec] = [:]
    private var order: [String] = []
    private var buckets: [String: [Double?]] = [:]

    public init(
        clockOrigin: String = ProductionTimingLedger.macUptimeClockOrigin,
        route: String = "this Mac",
        capacity: Int = 200,
        metrics: [BoundedTimingMetricSpec] = []
    ) {
        self.clockOrigin = clockOrigin
        self.route = route
        self.capacity = max(1, capacity)
        for spec in metrics {
            register(spec)
        }
    }

    public mutating func register(_ spec: BoundedTimingMetricSpec) {
        if specs[spec.key] == nil {
            order.append(spec.key)
        }
        specs[spec.key] = spec
    }

    /// Records a span `[startMs, endMs]` only if both endpoints belong to `clockOrigin`,
    /// are finite, and satisfy `endMs >= startMs`. Otherwise records `nil` (missing).
    @discardableResult
    public mutating func recordSpan(
        metric key: String,
        startMs: Double?,
        endMs: Double?,
        startClockOrigin: String? = nil,
        endClockOrigin: String? = nil
    ) -> Double? {
        let startOrigin = startClockOrigin ?? clockOrigin
        let endOrigin = endClockOrigin ?? clockOrigin
        guard startOrigin == clockOrigin && endOrigin == clockOrigin else {
            clockMismatchCount += 1
            append(nil, to: key)
            return nil
        }
        guard let startMs, let endMs, startMs.isFinite, endMs.isFinite else {
            append(nil, to: key)
            return nil
        }
        guard endMs >= startMs else {
            outOfOrderCount += 1
            append(nil, to: key)
            return nil
        }
        let duration = ((endMs - startMs) * 100.0).rounded() / 100.0
        append(duration, to: key)
        return duration
    }

    /// Records an explicit missing observation (`nil`), never `0`.
    public mutating func recordMissing(metric key: String) {
        append(nil, to: key)
    }

    public mutating func clear() {
        buckets.removeAll()
        clockMismatchCount = 0
        outOfOrderCount = 0
    }

    public func sample(for key: String, includeEmpty: Bool = false) -> TelemetryClockSample? {
        guard let spec = specs[key] else { return nil }
        let values = buckets[key] ?? []
        if values.isEmpty && !includeEmpty { return nil }
        let measured = values.compactMap { $0 }.count
        return TelemetryClockSample(
            label: spec.label,
            route: route,
            p50Ms: TelemetrySpanMath.nearestRankPercentile(values, percentile: 50),
            p95Ms: TelemetrySpanMath.nearestRankPercentile(values, percentile: 95),
            budgetMs: spec.budgetMs,
            strictBudget: spec.strictBudget,
            stage: spec.stage,
            clockOrigin: clockOrigin,
            sampleCount: measured,
            missingCount: values.count - measured
        )
    }

    public func samples(includeEmpty: Bool = false) -> [TelemetryClockSample] {
        order.compactMap { sample(for: $0, includeEmpty: includeEmpty) }
    }

    private mutating func append(_ value: Double?, to key: String) {
        guard specs[key] != nil else { return }
        var list = buckets[key, default: []]
        list.append(value)
        if list.count > capacity {
            list.removeFirst(list.count - capacity)
        }
        buckets[key] = list
    }
}

/// Displayed provider health status with route, sample count, and optional measured latency.
public struct TelemetryProviderHealth: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let tier: String
    public let route: String
    public let circuitOpen: Bool
    public let latencyMs: Double?
    public let sampleCount: Int
    public let missingCount: Int

    public init(
        id: String,
        name: String,
        tier: String,
        route: String = "unknown",
        circuitOpen: Bool = false,
        latencyMs: Double? = nil,
        sampleCount: Int = 0,
        missingCount: Int = 0
    ) {
        self.id = id
        self.name = name
        self.tier = tier
        self.route = route
        self.circuitOpen = circuitOpen
        self.latencyMs = latencyMs
        self.sampleCount = sampleCount
        self.missingCount = missingCount
    }

    public var displayLatency: String {
        guard sampleCount > 0, let latencyMs else { return "No measurements" }
        return String(format: "%.1f ms", latencyMs)
    }
}

/// Aggregates real `TelemetryAttemptRecord`s and raw (possibly out-of-order) events
/// into display-ready statistics without inventing providers or timings.
public struct TelemetryAggregator: Sendable {
    public private(set) var attempts: [TelemetryAttemptRecord] = []
    private var seenRoutes: Set<String> = []

    public init() {}

    public mutating func ingestAttempt(_ attempt: TelemetryAttemptRecord) {
        seenRoutes.insert(attempt.route)
        attempts.append(attempt)
    }

    /// Groups raw timing events (even when delivered out of order) by `(goalID, revision, attemptID)`.
    public mutating func ingestEvents(
        _ events: [TelemetryTimingEvent],
        clockOrigin: String = "brain.monotonic"
    ) {
        struct Key: Hashable {
            let goalID: String
            let revision: Int
            let attemptID: String
        }
        var grouped: [Key: [TelemetryTimingEvent]] = [:]
        var keyOrder: [Key] = []
        for event in events {
            let key = Key(goalID: event.goalID, revision: event.revision, attemptID: event.attemptID)
            if grouped[key] == nil { keyOrder.append(key) }
            grouped[key, default: []].append(event)
        }
        for key in keyOrder {
            guard let group = grouped[key] else { continue }
            let route = group.first(where: { !$0.route.isEmpty && $0.route != "unknown" })?.route ?? "unknown"
            let explicitCold = group.compactMap(\.coldStart).first
            let isCold: Bool
            if let explicitCold {
                isCold = explicitCold
            } else {
                isCold = !seenRoutes.contains(route)
            }
            seenRoutes.insert(route)
            let okFlags = group.compactMap(\.ok)
            let ok = okFlags.isEmpty ? true : okFlags.allSatisfy { $0 }
            let record = TelemetryAttemptRecord(
                goalID: key.goalID,
                revision: key.revision,
                attemptID: key.attemptID,
                clockOrigin: clockOrigin,
                route: route,
                provider: route == "unknown" ? nil : route,
                coldStart: isCold,
                ok: ok,
                events: group
            )
            attempts.append(record)
        }
    }

    public func clockSamples() -> [TelemetryClockSample] {
        guard !attempts.isEmpty else { return [] }
        let routes = Set(attempts.map(\.route)).sorted()
        var results: [TelemetryClockSample] = []

        for route in routes {
            let routeAttempts = attempts.filter { $0.route == route }
            for def in TimingSpanDefinition.canonical {
                let values = routeAttempts.map { $0.spansMs[def.key] ?? nil }
                let measuredCount = values.compactMap { $0 }.count
                let missingCount = values.count - measuredCount
                let coldValues = routeAttempts.filter(\.coldStart).map { $0.spansMs[def.key] ?? nil }
                let warmValues = routeAttempts.filter { !$0.coldStart }.map { $0.spansMs[def.key] ?? nil }
                guard measuredCount > 0 else { continue }
                results.append(
                    TelemetryClockSample(
                        label: def.label,
                        route: route,
                        p50Ms: TelemetrySpanMath.nearestRankPercentile(values, percentile: 50),
                        p95Ms: TelemetrySpanMath.nearestRankPercentile(values, percentile: 95),
                        budgetMs: def.budgetMs,
                        sampleCount: measuredCount,
                        missingCount: missingCount,
                        coldCount: coldValues.compactMap { $0 }.count,
                        warmCount: warmValues.compactMap { $0 }.count,
                        coldP50Ms: TelemetrySpanMath.nearestRankPercentile(coldValues, percentile: 50),
                        warmP50Ms: TelemetrySpanMath.nearestRankPercentile(warmValues, percentile: 50)
                    )
                )
            }

            let totals = routeAttempts.map(\.endToEndMs)
            let measuredTotals = totals.compactMap { $0 }.count
            let missingTotals = totals.count - measuredTotals
            let coldTotals = routeAttempts.filter(\.coldStart).map(\.endToEndMs)
            let warmTotals = routeAttempts.filter { !$0.coldStart }.map(\.endToEndMs)
            results.append(
                TelemetryClockSample(
                    label: "End-to-End (non-overlapping)",
                    route: route,
                    p50Ms: TelemetrySpanMath.nearestRankPercentile(totals, percentile: 50),
                    p95Ms: TelemetrySpanMath.nearestRankPercentile(totals, percentile: 95),
                    budgetMs: nil,
                    sampleCount: measuredTotals,
                    missingCount: missingTotals,
                    coldCount: coldTotals.compactMap { $0 }.count,
                    warmCount: warmTotals.compactMap { $0 }.count,
                    coldP50Ms: TelemetrySpanMath.nearestRankPercentile(coldTotals, percentile: 50),
                    warmP50Ms: TelemetrySpanMath.nearestRankPercentile(warmTotals, percentile: 50)
                )
            )
        }
        return results
    }

    public func providerHealth() -> [TelemetryProviderHealth] {
        let providerIDs = Set(attempts.compactMap(\.provider)).sorted()
        return providerIDs.map { providerID in
            let subset = attempts.filter { $0.provider == providerID }
            let route = subset.first?.route ?? "unknown"
            let totals = subset.map(\.endToEndMs)
            let measuredCount = totals.compactMap { $0 }.count
            let missingCount = totals.count - measuredCount
            let failedAll = !subset.isEmpty && subset.allSatisfy { !$0.ok }
            return TelemetryProviderHealth(
                id: providerID,
                name: providerID,
                tier: "Observed",
                route: route,
                circuitOpen: failedAll,
                latencyMs: TelemetrySpanMath.nearestRankPercentile(totals, percentile: 50),
                sampleCount: measuredCount,
                missingCount: missingCount
            )
        }
    }

    public var failedCount: Int {
        attempts.filter { !$0.ok }.count
    }

    public var anomalyCount: Int {
        attempts.reduce(0) { $0 + $1.anomalies.count }
    }
}
