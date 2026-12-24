import CryptoKit
import Foundation

/// Receipt document versions this process can read and write.
public enum ReceiptSchema {
    public static let minimum = 1
    public static let current = 2

    public static func accepts(_ version: Int) -> Bool {
        (minimum...current).contains(version)
    }
}

/// Opaque handle character set. These IDs are never derived from prompts or field text.
public enum OpaqueID {
    public static func valid(_ value: String) -> Bool {
        guard (1...80).contains(value.count) else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            CharacterSet.alphanumerics.contains(scalar) || scalar == "-" || scalar == "_"
        }
    }
}

/// HMAC-SHA256 over caller-supplied canonical bytes. The preimage is not stored.
public struct ComparisonDigest: Codable, Equatable, Sendable {
    public static let algorithmName = "hmac-sha256"

    public let keyID: String
    public let algorithm: String
    public let value: String

    public init(keyID: String, algorithm: String, value: String) {
        self.keyID = keyID
        self.algorithm = algorithm
        self.value = value
    }

    public static func hmacSHA256(keyID: String, key: Data, canonical: Data) -> ComparisonDigest {
        let code = HMAC<SHA256>.authenticationCode(for: canonical, using: SymmetricKey(data: key))
        let value = Data(code).map { String(format: "%02x", $0) }.joined()
        return ComparisonDigest(keyID: keyID, algorithm: algorithmName, value: value)
    }

    public var isValid: Bool {
        algorithm == Self.algorithmName && OpaqueID.valid(keyID)
            && value.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil
    }
}

public struct RouteMetadata: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Equatable, Sendable {
        case shortcut, planning, verification, transcription, vision
    }

    public let id: String
    public let role: Role
    /// Model identifier only. Endpoints, account secrets and prompts are not stored here.
    public let model: String?
    /// Origin and path. Query strings and fragments are removed before storage.
    public let endpoint: String?

    public init(id: String, role: Role, model: String? = nil, endpoint: String? = nil) {
        self.id = id
        self.role = role
        self.model = model
        self.endpoint = endpoint
    }

    public func sanitized() -> RouteMetadata {
        RouteMetadata(
            id: id,
            role: role,
            model: LedgerRedaction.auditToken(model),
            endpoint: LedgerRedaction.endpoint(endpoint)
        )
    }

    public var isValid: Bool {
        OpaqueID.valid(id)
            && (model == nil || LedgerRedaction.acceptsAuditToken(model!))
            && (endpoint == nil || LedgerRedaction.acceptsEndpoint(endpoint!))
    }
}

public struct TimingMetadata: Codable, Equatable, Sendable {
    public let decisionMS: Int?
    public let dispatchMS: Int?
    public let acknowledgementMS: Int?
    public let readbackMS: Int?

    public init(decisionMS: Int? = nil, dispatchMS: Int? = nil,
                acknowledgementMS: Int? = nil, readbackMS: Int? = nil) {
        self.decisionMS = decisionMS
        self.dispatchMS = dispatchMS
        self.acknowledgementMS = acknowledgementMS
        self.readbackMS = readbackMS
    }

    public var isValid: Bool {
        [decisionMS, dispatchMS, acknowledgementMS, readbackMS].allSatisfy { value in
            guard let value else { return true }
            return (0...86_400_000).contains(value)
        }
    }
}

/// How a saved cost should be read. Absent on older receipts, which stay unknown unless `estimated` says otherwise.
public enum CostBasis: String, Codable, Equatable, Sendable {
    case estimate
    case unknown
    case includedInPlan = "included in your plan"
    case planExtraCharges = "plan, extra charges possible"
    /// Only for a route the writer has verified runs on this Mac. A loopback address alone is not proof.
    case onThisMac = "on this Mac, no charge"

    /// Plan and unknown rows never carry an amount.
    public var carriesAmount: Bool { self == .estimate }
}

public struct CostMetadata: Codable, Equatable, Sendable {
    public let microUSD: Int
    public let estimated: Bool
    public let basis: CostBasis?

    public init(microUSD: Int, estimated: Bool, basis: CostBasis? = nil) {
        self.microUSD = microUSD
        self.estimated = estimated
        self.basis = basis
    }

    private enum CodingKeys: String, CodingKey { case microUSD, estimated, basis }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        microUSD = try container.decode(Int.self, forKey: .microUSD)
        estimated = try container.decode(Bool.self, forKey: .estimated)
        // A basis this build does not know reads as missing rather than discarding the receipt.
        basis = try? container.decodeIfPresent(CostBasis.self, forKey: .basis)
    }

    public var isValid: Bool { (0...1_000_000_000).contains(microUSD) }
}

/// A timing and evidence record for one local execution. Construct it by projecting
/// allowed fields, never by serializing raw events and removing known secrets.
/// Relative times start when the engine takes the plan, after user review.
public struct RunReceipt: Codable, Equatable, Sendable {
    public struct Mark: Codable, Equatable, Sendable {
        /// Zero denotes a run-level event before the first goal starts.
        public let index: Int
        public let phase: Phase
        public let milliseconds: Int

        public init(index: Int, phase: Phase, milliseconds: Int) {
            self.index = index
            self.phase = phase
            self.milliseconds = milliseconds
        }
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
    /// Schema version of this receipt. Version 1 is timing-only. Version 2 adds
    /// dispatch certainty and optional route, cost, digest and opaque effect IDs.
    public let version: Int
    public let id: UUID
    public let phase: Phase
    public let actions: Int
    public let observations: Int
    public let timeline: [Mark]
    public let dispatchCertainty: DispatchCertainty?
    public let effectID: String?
    public let attemptID: String?
    public let observationID: String?
    public let comparison: ComparisonDigest?
    public let route: RouteMetadata?
    public let timing: TimingMetadata?
    public let cost: CostMetadata?
    /// Closed audit token or the literal `redacted` after export sanitization.
    public let reason: String?
    /// When the task finished, whole seconds. Shown to the person only; never used for
    /// order, safety or deduplication. Older receipts have none.
    public let recordedAt: Date?

    public init(_ run: Run) {
        let timeline = run.events.compactMap { event -> Mark? in
            guard event.run == run.id else { return nil }
            return Mark(index: event.index, phase: event.phase, milliseconds: event.milliseconds)
        }
        let certainty = Self.deriveCertainty(actions: run.actions, phase: run.phase, timeline: timeline)
        let dispatchMS = Self.dispatchTime(actions: run.actions, timeline: timeline)
        let readbackMS = timeline.first { $0.phase == .verified }?.milliseconds
        let timing = TimingMetadata(decisionMS: nil, dispatchMS: dispatchMS,
                                    acknowledgementMS: nil, readbackMS: readbackMS)
        self.init(version: ReceiptSchema.current, id: run.id, phase: run.phase,
                  actions: run.actions, observations: run.observations, timeline: timeline,
                  issue: run.issue, dispatchCertainty: certainty,
                  timing: timing.hasMeasurement ? timing : nil, reason: run.issue?.rawValue)
    }

    public init(version: Int = ReceiptSchema.current, id: UUID, phase: Phase,
                actions: Int, observations: Int, timeline: [Mark], issue: RunIssue? = nil,
                dispatchCertainty: DispatchCertainty? = nil, effectID: String? = nil,
                attemptID: String? = nil, observationID: String? = nil,
                comparison: ComparisonDigest? = nil, route: RouteMetadata? = nil,
                timing: TimingMetadata? = nil, cost: CostMetadata? = nil, reason: String? = nil,
                recordedAt: Date? = nil) {
        self.issue = issue
        self.version = version
        self.id = id
        self.phase = phase
        self.actions = actions
        self.observations = observations
        self.timeline = timeline
        self.dispatchCertainty = dispatchCertainty
        self.effectID = effectID
        self.attemptID = attemptID
        self.observationID = observationID
        self.comparison = comparison
        self.route = route
        self.timing = timing
        self.cost = cost
        self.reason = reason
        self.recordedAt = recordedAt.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970.rounded(.down)) }
    }

    public var durationMS: Int { timeline.last?.milliseconds ?? 0 }
    public var firstVerifiedMS: Int? { timeline.first { $0.phase == .verified }?.milliseconds }

    /// Dispatch is announced before the final cancellation check. Only count
    /// announcements covered by the engine's actual action count. This records
    /// the start of an attempt, never an acknowledgement from another app.
    public var firstDispatchMS: Int? { Self.dispatchTime(actions: actions, timeline: timeline) }

    public var verifiedGoals: Int { timeline.filter { $0.phase == .verified }.count }

    public static func deriveCertainty(actions: Int, phase: Phase, timeline: [Mark]) -> DispatchCertainty {
        if actions <= 0 { return .notSent }
        if phase == .complete || timeline.contains(where: { $0.phase == .verified }) {
            return .observedEffect
        }
        return .possiblySent
    }

    private static func dispatchTime(actions: Int, timeline: [Mark]) -> Int? {
        guard actions > 0 else { return nil }
        return timeline.first { $0.phase == .dispatching }?.milliseconds
    }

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

    public func sanitized() -> RunReceipt {
        RunReceipt(version: version, id: id, phase: phase, actions: actions, observations: observations,
                   timeline: timeline, issue: issue, dispatchCertainty: dispatchCertainty,
                   effectID: effectID, attemptID: attemptID, observationID: observationID,
                   comparison: comparison, route: route?.sanitized(), timing: timing, cost: cost,
                   reason: LedgerRedaction.auditOrRedacted(reason), recordedAt: recordedAt)
    }

    private enum CodingKeys: String, CodingKey {
        case recordedAt
        case issue, version, id, phase, actions, observations, timeline
        case dispatchCertainty, effectID, attemptID, observationID
        case comparison, route, timing, cost, reason
    }

    public func encode(to encoder: Encoder) throws {
        let clean = sanitized()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(clean.issue, forKey: .issue)
        try container.encode(clean.version, forKey: .version)
        try container.encode(clean.id, forKey: .id)
        try container.encode(clean.phase, forKey: .phase)
        try container.encode(clean.actions, forKey: .actions)
        try container.encode(clean.observations, forKey: .observations)
        try container.encode(clean.timeline, forKey: .timeline)
        try container.encodeIfPresent(clean.dispatchCertainty, forKey: .dispatchCertainty)
        try container.encodeIfPresent(clean.effectID, forKey: .effectID)
        try container.encodeIfPresent(clean.attemptID, forKey: .attemptID)
        try container.encodeIfPresent(clean.observationID, forKey: .observationID)
        try container.encodeIfPresent(clean.comparison, forKey: .comparison)
        try container.encodeIfPresent(clean.route, forKey: .route)
        try container.encodeIfPresent(clean.timing, forKey: .timing)
        try container.encodeIfPresent(clean.cost, forKey: .cost)
        try container.encodeIfPresent(clean.reason, forKey: .reason)
        try container.encodeIfPresent(clean.recordedAt?.timeIntervalSince1970, forKey: .recordedAt)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        issue = try container.decodeIfPresent(RunIssue.self, forKey: .issue)
        version = try container.decode(Int.self, forKey: .version)
        id = try container.decode(UUID.self, forKey: .id)
        phase = try container.decode(Phase.self, forKey: .phase)
        actions = try container.decode(Int.self, forKey: .actions)
        observations = try container.decode(Int.self, forKey: .observations)
        timeline = try container.decode([Mark].self, forKey: .timeline)
        dispatchCertainty = try container.decodeIfPresent(DispatchCertainty.self, forKey: .dispatchCertainty)
        effectID = try container.decodeIfPresent(String.self, forKey: .effectID)
        attemptID = try container.decodeIfPresent(String.self, forKey: .attemptID)
        observationID = try container.decodeIfPresent(String.self, forKey: .observationID)
        comparison = try container.decodeIfPresent(ComparisonDigest.self, forKey: .comparison)
        route = try container.decodeIfPresent(RouteMetadata.self, forKey: .route)
        timing = try container.decodeIfPresent(TimingMetadata.self, forKey: .timing)
        cost = try container.decodeIfPresent(CostMetadata.self, forKey: .cost)
        reason = try container.decodeIfPresent(String.self, forKey: .reason)
        // A damaged time is dropped, never a reason to discard the receipt.
        let seconds = try? container.decodeIfPresent(Double.self, forKey: .recordedAt)
        recordedAt = seconds.flatMap { $0 }.flatMap { $0.isFinite && $0 > 0 && $0 < 4_102_444_800 ? Date(timeIntervalSince1970: $0) : nil }
    }
}

extension TimingMetadata {
    var hasMeasurement: Bool {
        decisionMS != nil || dispatchMS != nil || acknowledgementMS != nil || readbackMS != nil
    }
}

/// An in-flight effect that must survive restarts until an explicit reconciliation.
public struct UnresolvedEffectRecord: Codable, Equatable, Sendable, Identifiable {
    public let schema: Int
    public let id: String
    public let effectID: String
    public let attemptID: String
    public let receiptID: UUID?
    public let certainty: DispatchCertainty
    public let reason: String
    public let comparison: ComparisonDigest?
    public let route: RouteMetadata?
    public let timing: TimingMetadata?
    public let cost: CostMetadata?
    public var reconciled: Bool

    public init(schema: Int = ReceiptSchema.current, id: String, effectID: String, attemptID: String,
                receiptID: UUID? = nil, certainty: DispatchCertainty, reason: String,
                comparison: ComparisonDigest? = nil, route: RouteMetadata? = nil,
                timing: TimingMetadata? = nil, cost: CostMetadata? = nil, reconciled: Bool = false) {
        self.schema = schema
        self.id = id
        self.effectID = effectID
        self.attemptID = attemptID
        self.receiptID = receiptID
        self.certainty = certainty
        self.reason = reason
        self.comparison = comparison
        self.route = route
        self.timing = timing
        self.cost = cost
        self.reconciled = reconciled
    }

    public func sanitized() -> UnresolvedEffectRecord {
        UnresolvedEffectRecord(
            schema: schema, id: id, effectID: effectID, attemptID: attemptID, receiptID: receiptID,
            certainty: certainty, reason: LedgerRedaction.auditOrRedacted(reason) ?? "redacted",
            comparison: comparison, route: route?.sanitized(), timing: timing, cost: cost,
            reconciled: reconciled
        )
    }

    public var isStructurallyValid: Bool {
        schema == ReceiptSchema.current
            && OpaqueID.valid(id) && OpaqueID.valid(effectID) && OpaqueID.valid(attemptID)
            && LedgerRedaction.acceptsAuditToken(reason)
            && (comparison?.isValid ?? true)
            && (route?.isValid ?? true)
            && (timing?.isValid ?? true)
            && (cost?.isValid ?? true)
            && (reconciled ? certainty != .possiblySent : certainty == .possiblySent)
    }
}

public enum LedgerRedaction {
    private static let bannedKeyFragments = [
        "prompt", "secret", "token", "password", "field", "content", "authorization",
        "cookie", "query", "raw", "argument", "body", "message", "apikey", "api_key"
    ]

    public static func acceptsAuditToken(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z0-9_.:-]{1,80}$"#, options: .regularExpression) != nil
            && !value.contains("://") && !value.contains("?") && !value.lowercased().contains("sk-")
    }

    public static func acceptsEndpoint(_ value: String) -> Bool {
        (value.hasPrefix("https://") || value.hasPrefix("http://"))
            && !value.contains("?") && !value.contains("#") && !value.contains(" ")
            && !value.contains("[redacted]") && value.count <= 200
            && !value.lowercased().contains("sk-")
    }

    public static func auditToken(_ value: String?) -> String? {
        guard let value, acceptsAuditToken(value) else { return nil }
        return value
    }

    public static func auditOrRedacted(_ value: String?) -> String? {
        guard let value else { return nil }
        if acceptsAuditToken(value) { return value }
        let scrubbed = scrub(value)
        if acceptsAuditToken(scrubbed) { return scrubbed }
        return "redacted"
    }

    public static func endpoint(_ value: String?) -> String? {
        guard let value else { return nil }
        let stripped = stripURLQueries(scrub(value))
        return acceptsEndpoint(stripped) ? stripped : nil
    }

    public static func scrub(_ text: String) -> String {
        if text.lowercased().contains("ignore previous") { return "[redacted]" }
        var result = replace(text, pattern: #"(?i)\b(prompt|secrets?|tokens?|passwords?|contents?|fields?|api[_-]?key|authorization)\b\s*[:=]\s*\S+"#,
                             template: "$1=[redacted]")
        let tokens = [
            #"(?i)\bbearer\s+[A-Za-z0-9._~+/=-]{8,}"#,
            #"\bsk-[A-Za-z0-9_\-]{8,}"#,
            #"\bghp_[A-Za-z0-9]{8,}"#,
            #"\bgithub_pat_[A-Za-z0-9_]{8,}"#,
            #"\bxox[baprs]-[A-Za-z0-9-]{8,}"#,
            #"\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#
        ]
        for pattern in tokens {
            result = replace(result, pattern: pattern, template: "[redacted]")
        }
        return stripURLQueries(result)
    }

    public static func stripURLQueries(_ text: String) -> String {
        var output = ""
        var index = text.startIndex
        while index < text.endIndex {
            let rest = text[index...]
            let scheme = rest.hasPrefix("https://") ? "https://" : (rest.hasPrefix("http://") ? "http://" : nil)
            if let scheme {
                var end = index
                while end < text.endIndex, !text[end].isWhitespace, text[end] != "\"", text[end] != "'" {
                    end = text.index(after: end)
                }
                var url = String(text[index..<end])
                if let cut = url.firstIndex(where: { $0 == "?" || $0 == "#" }) {
                    url = String(url[..<cut])
                }
                output += url
                _ = scheme
                index = end
            } else {
                output.append(text[index])
                index = text.index(after: index)
            }
        }
        return output
    }

    public static func keepsKey(_ key: String) -> Bool {
        let folded = key.lowercased()
        return !bannedKeyFragments.contains { folded.contains($0) }
    }

    private static func replace(_ text: String, pattern: String, template: String) -> String {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return expression.stringByReplacingMatches(in: text, range: range, withTemplate: template)
    }
}

public enum LedgerExport {
    public static func json(receipts: [RunReceipt], effects: [UnresolvedEffectRecord],
                            extra: [String: String] = [:]) -> Data {
        let root = document(receipts: receipts, effects: effects, extra: extra)
        return (try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])) ?? Data()
    }

    public static func markdown(receipts: [RunReceipt], effects: [UnresolvedEffectRecord],
                                extra: [String: String] = [:]) -> String {
        let cleanReceipts = receipts.map { $0.sanitized() }
        let cleanEffects = effects.map { $0.sanitized() }
        var lines = [
            "# Canopy run history (redacted)",
            "",
            "Schema: \(ReceiptSchema.current)",
            "Receipts: \(cleanReceipts.count)",
            "Unresolved effects: \(cleanEffects.filter { !$0.reconciled }.count)",
            ""
        ]
        for receipt in cleanReceipts {
            lines.append("## Receipt \(receipt.id.uuidString)")
            lines.append("- Action: \(action(receipt))")
            lines.append("- Outcome: \(receipt.phase.rawValue)")
            lines.append("- Reason: \(receipt.reason ?? receipt.issue?.rawValue ?? "none")")
            lines.append("- Timing: \(receipt.durationMS) ms")
            if let route = receipt.route {
                lines.append("- Route: \(route.role.rawValue) \(route.id)")
                if let model = route.model { lines.append("- Model: \(model)") }
                if let endpoint = route.endpoint { lines.append("- Endpoint: \(endpoint)") }
            }
            if let cost = receipt.cost {
                lines.append("- Cost: \(cost.microUSD) microUSD\(cost.estimated ? " estimated" : "")\(cost.basis.map { " (\($0.rawValue))" } ?? "")")
            }
            lines.append("- Dispatch certainty: \(receipt.dispatchCertainty?.rawValue ?? "unspecified")")
            if let comparison = receipt.comparison, comparison.isValid {
                lines.append("- Comparison: \(comparison.algorithm) \(comparison.keyID) \(comparison.value)")
            }
            lines.append("")
        }
        for effect in cleanEffects {
            let title = effect.reconciled ? "Reconciled effect" : "Unresolved effect"
            lines.append("## \(title) \(effect.effectID)")
            lines.append("- Attempt: \(effect.attemptID)")
            lines.append("- Outcome: \(effect.reconciled ? "reconciled" : "unresolved")")
            lines.append("- Reason: \(effect.reason)")
            lines.append("- Dispatch certainty: \(effect.certainty.rawValue)")
            if let route = effect.route {
                lines.append("- Route: \(route.role.rawValue) \(route.id)")
            }
            if let cost = effect.cost {
                lines.append("- Cost: \(cost.microUSD) microUSD\(cost.estimated ? " estimated" : "")")
            }
            if let timing = effect.timing?.dispatchMS {
                lines.append("- Timing: \(timing) ms")
            }
            lines.append("")
        }
        for (key, value) in keptExtra(extra).sorted(by: { $0.key < $1.key }) {
            lines.append("- Note (\(key)): \(value)")
        }
        return lines.joined(separator: "\n")
    }

    private static func document(receipts: [RunReceipt], effects: [UnresolvedEffectRecord],
                                 extra: [String: String]) -> [String: Any] {
        var root: [String: Any] = [
            "schema": ReceiptSchema.current,
            "receipts": receipts.map { row($0.sanitized()) },
            "unresolved": effects.map { row($0.sanitized()) }
        ]
        let notes = keptExtra(extra)
        if !notes.isEmpty { root["notes"] = notes }
        return root
    }

    private static func keptExtra(_ extra: [String: String]) -> [String: String] {
        var kept: [String: String] = [:]
        for (key, value) in extra where LedgerRedaction.keepsKey(key) {
            let scrubbed = LedgerRedaction.scrub(value)
            if LedgerRedaction.acceptsEndpoint(scrubbed) || LedgerRedaction.acceptsAuditToken(scrubbed) {
                kept[key] = scrubbed
            } else if scrubbed != value {
                kept[key] = scrubbed == "[redacted]" ? scrubbed : LedgerRedaction.auditOrRedacted(scrubbed) ?? "[redacted]"
            } else {
                kept[key] = "[redacted]"
            }
        }
        return kept
    }

    private static func action(_ receipt: RunReceipt) -> String {
        receipt.actions > 0 ? "dispatch" : "observe"
    }

    private static func row(_ receipt: RunReceipt) -> [String: Any] {
        var row: [String: Any] = [
            "id": receipt.id.uuidString,
            "version": receipt.version,
            "action": action(receipt),
            "outcome": receipt.phase.rawValue,
            "timingMS": receipt.durationMS
        ]
        if let reason = receipt.reason ?? receipt.issue?.rawValue { row["reason"] = reason }
        if let certainty = receipt.dispatchCertainty { row["dispatchCertainty"] = certainty.rawValue }
        if let route = receipt.route {
            row["routeID"] = route.id
            row["routeRole"] = route.role.rawValue
            if let model = route.model { row["model"] = model }
            if let endpoint = route.endpoint { row["endpoint"] = endpoint }
        }
        if let cost = receipt.cost {
            row["costMicroUSD"] = cost.microUSD
            row["costEstimated"] = cost.estimated
            if let basis = cost.basis { row["costBasis"] = basis.rawValue }
        }
        if let timing = receipt.timing {
            if let value = timing.decisionMS { row["decisionMS"] = value }
            if let value = timing.dispatchMS { row["dispatchMS"] = value }
            if let value = timing.acknowledgementMS { row["acknowledgementMS"] = value }
            if let value = timing.readbackMS { row["readbackMS"] = value }
        }
        if let comparison = receipt.comparison, comparison.isValid {
            row["comparisonKeyID"] = comparison.keyID
            row["comparisonAlgorithm"] = comparison.algorithm
            row["comparisonDigest"] = comparison.value
        }
        if let effectID = receipt.effectID { row["effectID"] = effectID }
        if let attemptID = receipt.attemptID { row["attemptID"] = attemptID }
        return row
    }

    private static func row(_ effect: UnresolvedEffectRecord) -> [String: Any] {
        var row: [String: Any] = [
            "id": effect.id,
            "effectID": effect.effectID,
            "attemptID": effect.attemptID,
            "schema": effect.schema,
            "outcome": effect.reconciled ? "reconciled" : "unresolved",
            "reason": effect.reason,
            "dispatchCertainty": effect.certainty.rawValue,
            "reconciled": effect.reconciled
        ]
        if let route = effect.route {
            row["routeID"] = route.id
            row["routeRole"] = route.role.rawValue
        }
        if let cost = effect.cost { row["costMicroUSD"] = cost.microUSD }
        if let timing = effect.timing?.dispatchMS { row["timingMS"] = timing }
        if let comparison = effect.comparison, comparison.isValid {
            row["comparisonDigest"] = comparison.value
        }
        return row
    }
}
