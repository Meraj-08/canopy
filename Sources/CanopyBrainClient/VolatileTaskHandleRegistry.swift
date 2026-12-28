import CoreGraphics
import CryptoKit
import Foundation

private let nullIdentity = UUID(uuid: (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0))

/// Isolated, unwired volatile prototype modeling the native Swift task-bound handle lifecycle
/// against A3 (`task_references.py` @ `dc51e56c`) and A4 (`task_correction.py` / PR #305 @ `d4f4469f`).
///
/// Strictly synthetic:
/// - Zero live AX reads (`ApplicationServices` is intentionally not imported).
/// - Zero persistence, zero logging, zero production importers, zero dispatch/input authority.
/// - Fake anchors and synthetic consent snapshots only.
public struct VolatileLiveScope: Codable, Sendable, Equatable {
    public let appID: String
    public let windowID: UInt32?
    public let taskID: String
    public let scopeID: UUID?
    public let displayID: UInt32?
    public let provider: String

    enum CodingKeys: String, CodingKey {
        case appID = "app_id"
        case windowID = "window_id"
        case taskID = "task_id"
        case scopeID = "scope_id"
        case displayID = "display_id"
        case provider
    }

    public init(
        appID: String,
        windowID: UInt32?,
        taskID: String,
        scopeID: UUID?,
        displayID: UInt32?,
        provider: String
    ) {
        self.appID = appID
        self.windowID = windowID
        self.taskID = taskID
        self.scopeID = scopeID
        self.displayID = displayID
        self.provider = provider
    }

    /// Mirrors Python `LiveScope.complete` (plus explicit non-empty `provider`).
    /// AX-only surfaces lacking `windowID` or a single pinned `displayID` are incomplete.
    public var isComplete: Bool {
        !appID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !taskID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !provider.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && scopeID != nil && scopeID != nullIdentity
            && (windowID ?? 0) != 0
            && (displayID ?? 0) != 0
    }
}

/// Explicit native consent snapshot resolving O2 conflict #2 (`SharingChoices` granularity).
/// `provider_consent` is NOT a single native bit: Swift tracks per-company `{text, pictures, notes}`
/// independently from AX trust and bundle privacy exclusions.
public struct VolatileConsentSnapshot: Sendable, Equatable {
    public let axTrusted: Bool
    public let appAllowedByPolicy: Bool
    public let excludedBundle: Bool
    public let privateOrSecureWindow: Bool
    public let sharingCompany: SharingCompany?
    public let sharingChoices: SharingChoices
    public let requiresPictures: Bool

    public init(
        axTrusted: Bool,
        appAllowedByPolicy: Bool,
        excludedBundle: Bool = false,
        privateOrSecureWindow: Bool = false,
        sharingCompany: SharingCompany?,
        sharingChoices: SharingChoices,
        requiresPictures: Bool = false
    ) {
        self.axTrusted = axTrusted
        self.appAllowedByPolicy = appAllowedByPolicy
        self.excludedBundle = excludedBundle
        self.privateOrSecureWindow = privateOrSecureWindow
        self.sharingCompany = sharingCompany
        self.sharingChoices = sharingChoices
        self.requiresPictures = requiresPictures
    }

    public var appPermissionGranted: Bool {
        axTrusted && appAllowedByPolicy && !excludedBundle && !privateOrSecureWindow
    }

    /// Requires a known `SharingCompany` route and explicit `text` sharing
    /// (plus `pictures` when `requiresPictures` is true).
    public var providerConsentGranted: Bool {
        guard let company = sharingCompany else { return false }
        guard sharingChoices.allows(.text, company) else { return false }
        if requiresPictures && !sharingChoices.allows(.pictures, company) {
            return false
        }
        return true
    }

    public var isFullyGranted: Bool {
        appPermissionGranted && providerConsentGranted
    }
}

/// Synthetic mirror of `WebFramePath` (conflict #6).
/// Any reload, origin/URL drift, child-root replacement, tab switch, or hidden/unloaded frame
/// invalidates the web anchor — AX handles inside `AXWebArea` are never reused across reloads.
public struct VolatileFakeWebFramePath: Sendable, Equatable {
    public let areaChainIDs: [UUID]
    public let origins: [String]
    // Match WebFramePath.Layer byte-for-byte, including path, query and fragment.
    private let layerURLBytes: [Data]
    public let bounds: [CGRect]
    public let childRootIDs: [UUID]
    public let tabSelections: [UUID: Bool]
    public let loaded: Bool
    public let busy: Bool
    public let hidden: Bool

    public init(
        areaChainIDs: [UUID],
        origins: [String],
        layerURLs: [String],
        bounds: [CGRect],
        childRootIDs: [UUID],
        tabSelections: [UUID: Bool],
        loaded: Bool = true,
        busy: Bool = false,
        hidden: Bool = false
    ) {
        self.areaChainIDs = areaChainIDs
        self.origins = origins
        self.layerURLBytes = layerURLs.map { Data($0.utf8) }
        self.bounds = bounds
        self.childRootIDs = childRootIDs
        self.tabSelections = tabSelections
        self.loaded = loaded
        self.busy = busy
        self.hidden = hidden
    }

    public var isReadable: Bool {
        loaded && !busy && !hidden
            && !areaChainIDs.isEmpty
            && areaChainIDs.count == origins.count
            && areaChainIDs.count == layerURLBytes.count
            && layerURLBytes.allSatisfy { !$0.isEmpty }
            && origins.allSatisfy { !$0.isEmpty }
            && bounds.count == areaChainIDs.count
            && bounds.allSatisfy { !$0.isEmpty && !$0.isNull && !$0.isInfinite }
            && !childRootIDs.isEmpty
    }

    public func matches(_ other: VolatileFakeWebFramePath) -> Bool {
        isReadable && other.isReadable && self == other
    }
}

/// Synthetic native anchor kept strictly inside the Swift registry (never serialized to Python).
/// Contains no live `AXUIElement`.
public struct VolatileFakeAnchor: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case nativeAX
        case webControl(VolatileFakeWebFramePath)
        /// Explicitly models O2 conflict #1: background cross-app AX source not currently readable.
        case backgroundCrossAppUnsupported
    }

    public let kind: Kind
    public let anchorID: UUID
    public let pid: pid_t
    public let bundle: String
    public let windowID: UInt32
    public let displayID: UInt32
    public let documentID: String
    public let ancestryIDs: [UUID]
    public let role: String
    public let label: String
    public let enabled: Bool
    public let sensitive: Bool
    public let ambiguous: Bool
    public let lookAlikeConflict: Bool

    public init(
        kind: Kind = .nativeAX,
        anchorID: UUID,
        pid: pid_t,
        bundle: String,
        windowID: UInt32,
        displayID: UInt32,
        documentID: String,
        ancestryIDs: [UUID],
        role: String,
        label: String,
        enabled: Bool = true,
        sensitive: Bool = false,
        ambiguous: Bool = false,
        lookAlikeConflict: Bool = false
    ) {
        self.kind = kind
        self.anchorID = anchorID
        self.pid = pid
        self.bundle = bundle
        self.windowID = windowID
        self.displayID = displayID
        self.documentID = documentID
        self.ancestryIDs = ancestryIDs
        self.role = role
        self.label = label
        self.enabled = enabled
        self.sensitive = sensitive
        self.ambiguous = ambiguous
        self.lookAlikeConflict = lookAlikeConflict
    }

    public var hasValidIdentity: Bool {
        pid > 0 && !bundle.isEmpty && windowID != 0 && displayID != 0
            && anchorID != nullIdentity && !documentID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !ancestryIDs.isEmpty && !role.isEmpty
    }
}

/// Synthetic result of an async re-read for one `VolatileReferenceCheck`.
/// Represents what a future live Swift issuer would read on `@MainActor` for `(source, activeScope)`.
public struct VolatileAnchorObservation: Sendable, Equatable {
    public let sourceReadable: Bool
    public let observedSource: VolatileLiveScope
    public let observedActiveScope: VolatileLiveScope
    public let observedAnchor: VolatileFakeAnchor?
    public let siblingMatchCount: Int
    public let consent: VolatileConsentSnapshot
    /// Optional native capture/layout metadata (#299 delta — absent on pure A3 `ReferenceCheck`).
    public let captureGeneration: UInt64?
    public let layoutRevision: UInt64?

    public init(
        sourceReadable: Bool = true,
        observedSource: VolatileLiveScope,
        observedActiveScope: VolatileLiveScope,
        observedAnchor: VolatileFakeAnchor?,
        siblingMatchCount: Int = 1,
        consent: VolatileConsentSnapshot,
        captureGeneration: UInt64? = nil,
        layoutRevision: UInt64? = nil
    ) {
        self.sourceReadable = sourceReadable
        self.observedSource = observedSource
        self.observedActiveScope = observedActiveScope
        self.observedAnchor = observedAnchor
        self.siblingMatchCount = siblingMatchCount
        self.consent = consent
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
    }
}

/// Owner context snapshot mirroring A3 `dc51e56c` `ReferenceContext` plus #305 lifecycle fields.
public struct VolatileReferenceContext: Sendable, Equatable {
    public let snapshotID: UUID
    public let scope: VolatileLiveScope
    public let grant: UUID
    public let correctionEpoch: UInt64
    public let approvalEpoch: UInt64
    public let planRevision: UInt64
    public let paused: Bool
    public let fenced: Bool
    public let activeWaitToken: UUID?

    public init(
        snapshotID: UUID = UUID(),
        scope: VolatileLiveScope,
        grant: UUID,
        correctionEpoch: UInt64,
        approvalEpoch: UInt64,
        planRevision: UInt64,
        paused: Bool,
        fenced: Bool,
        activeWaitToken: UUID?
    ) {
        self.snapshotID = snapshotID
        self.scope = scope
        self.grant = grant
        self.correctionEpoch = correctionEpoch
        self.approvalEpoch = approvalEpoch
        self.planRevision = planRevision
        self.paused = paused
        self.fenced = fenced
        self.activeWaitToken = activeWaitToken
    }
}

/// Request sent to the async fake anchor resolver (mirrors A3 `ReferenceCheck`).
public struct VolatileReferenceCheck: Sendable, Equatable {
    public let context: VolatileReferenceContext
    public let planRevision: UInt64
    public let cmdID: String
    public let handle: UUID
    public let source: VolatileLiveScope
    public let expectedCaptureGeneration: UInt64?
    public let expectedLayoutRevision: UInt64?
}

/// Closed failure taxonomy separating fail-closed mismatches from explicitly unsupported cases.
public enum VolatileHandleFailureReason: String, Codable, Sendable, Equatable {
    case missingOrIncompleteScope = "missing_or_incomplete_scope"
    case missingWindowOrDisplayID = "missing_window_or_display_id"
    case missingProviderRoute = "missing_provider_route"
    case appPermissionDenied = "app_permission_denied"
    case providerConsentDenied = "provider_consent_denied"
    case excludedOrSecureContent = "excluded_or_secure_content"
    case authorityRevokedOrStopped = "authority_revoked_or_stopped"
    case grantChanged = "grant_changed"
    case correctionEpochChanged = "correction_epoch_changed"
    case goalChanged = "goal_changed"
    case paused = "paused"
    case fencedUnresolvedWrite = "fenced_unresolved_write"
    case invalidOrReusedWaitToken = "invalid_or_reused_wait_token"
    case expired = "expired"
    case staleRevision = "stale_revision"
    case notGroundedForRevision = "not_grounded_for_revision"
    case duplicateCommandOrHandle = "duplicate_command_or_handle"
    case resultMissingOrRevisionMismatch = "result_missing_or_revision_mismatch"
    case parentMissingOrNotGrounded = "parent_missing_or_not_grounded"
    case anchorMissingOrMismatched = "anchor_missing_or_mismatched"
    case ancestryMismatch = "ancestry_mismatch"
    case webFrameReloadOrDrift = "web_frame_reload_or_drift"
    case ambiguousOrLookAlike = "ambiguous_or_look_alike"
    /// Explicitly unsupported on macOS without retaining/probing background AX across apps (conflict #1).
    case unsupportedBackgroundCrossAppSource = "unsupported_background_cross_app_source"
    /// Explicitly unsupported: caller requested binding to #299 motion without native capture/layout tuple (conflict #7).
    case missingCaptureOrLayoutTupleForMotion = "missing_capture_or_layout_tuple_for_motion"
    case staleValidationDiscarded = "stale_validation_discarded"
    case handleNotFound = "handle_not_found"
}

/// Wire-shaped advisory evidence mirroring A3 `ReferenceEvidence`.
public struct VolatileReferenceEvidence: Sendable, Equatable {
    public let matches: [UUID]
    public let appPermission: Bool
    public let providerConsent: Bool
    public let failureReason: VolatileHandleFailureReason?

    /// Only indicates that a complete native tuple was rematched. Never grants input authority.
    public let motionEligible: Bool

    public static func matched(_ handle: UUID, motionEligible: Bool = false) -> Self {
        Self(matches: [handle], appPermission: true, providerConsent: true, failureReason: nil, motionEligible: motionEligible)
    }

    public static func denied(
        _ reason: VolatileHandleFailureReason,
        appPermission: Bool,
        providerConsent: Bool
    ) -> Self {
        Self(matches: [], appPermission: appPermission, providerConsent: providerConsent, failureReason: reason, motionEligible: false)
    }
}

/// Result of an issuer/reground/resolve operation carrying explicit failure reason for diagnostics.
public struct VolatileHandleOutcome<Value: Sendable & Equatable>: Sendable, Equatable {
    public let value: Value?
    public let evidence: VolatileReferenceEvidence?
    public let failureReason: VolatileHandleFailureReason?

    public static func ok(_ value: Value, evidence: VolatileReferenceEvidence) -> Self {
        Self(value: value, evidence: evidence, failureReason: nil)
    }

    public static func fail(
        _ reason: VolatileHandleFailureReason,
        evidence: VolatileReferenceEvidence? = nil
    ) -> Self {
        Self(value: nil, evidence: evidence, failureReason: reason)
    }
}

/// Isolated volatile `@MainActor` prototype of a task-bound object handle registry.
///
/// Ownership invariants (aligned with A3 `dc51e56c` and #305 `d4f4469f`):
/// 1. Stable `grant: UUID` across authorized surface changes; rotating `scope.scopeID` alone does not purge.
/// 2. Separate `correctionEpoch` (always advances on correction, even with unchanged goal) and
///    `approvalEpoch` (advances on every current Wait/interruption even when `planRevision` is unchanged).
/// 3. One-use `waitToken` for Wait -> Continue; unresolved/stopped-write `fenced` state blocks Continue.
/// 4. 120s monotonic TTL (`ContinuousClock`) keeps running during Wait and is never renewed.
/// 5. Map-local salted SHA-256 `goalTag` retires lineage if `plan.goal` changes without an epoch bump.
/// 6. Post-await recheck discards late positive replies and isolates stale async failures from newer contexts.
/// 7. Never persists handles, never retains raw goal text, and never conveys input authority.
@MainActor
public final class VolatileTaskHandleRegistry {
    public typealias FakeAnchorResolver = @Sendable (VolatileReferenceCheck) async throws -> VolatileAnchorObservation?

    private struct Entry {
        let handle: UUID
        let source: VolatileLiveScope
        let anchor: VolatileFakeAnchor
        let parent: String?
        let resultRevision: UInt64
        var groundedRevision: UInt64
        let captureGeneration: UInt64?
        let layoutRevision: UInt64?
    }

    public static let defaultTTL: Duration = .seconds(120)

    private let taskID: String
    private let grant: UUID
    private let provider: String
    private let ttl: Duration
    private let nowProvider: @Sendable () -> ContinuousClock.Instant
    private let startedAt: ContinuousClock.Instant

    private var salt: Data
    private var goalTag: Data?
    private var correctionEpoch: UInt64
    private var approvalEpoch: UInt64
    private var planRevision: UInt64
    private var activeScope: VolatileLiveScope
    private var paused = false
    private var fenced = false
    private var activeWaitToken: UUID?
    private var purged = false
    private var contextSnapshotID = UUID()
    private var verifiedResults: [String: UInt64]
    private var receipts: [String: UInt64]
    private var entries: [String: Entry] = [:]

    public private(set) var lastFailureReason: VolatileHandleFailureReason?

    public var isPurged: Bool { purged }
    public var entryCount: Int { entries.count }

    public var currentContext: VolatileReferenceContext {
        VolatileReferenceContext(
            snapshotID: contextSnapshotID,
            scope: activeScope,
            grant: grant,
            correctionEpoch: correctionEpoch,
            approvalEpoch: approvalEpoch,
            planRevision: planRevision,
            paused: paused,
            fenced: fenced,
            activeWaitToken: activeWaitToken
        )
    }

    public init?(
        scope: VolatileLiveScope,
        grant: UUID,
        correctionEpoch: UInt64,
        approvalEpoch: UInt64,
        planRevision: UInt64,
        goal: String,
        verifiedResults: [String: UInt64] = [:],
        receipts: [String: UInt64] = [:],
        ttl: Duration = VolatileTaskHandleRegistry.defaultTTL,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { .now }
    ) {
        guard scope.isComplete, grant != nullIdentity, planRevision >= 1,
              correctionEpoch < .max, approvalEpoch < .max,
              ttl > .zero, ttl <= Self.defaultTTL else { return nil }
        self.correctionEpoch = correctionEpoch
        self.approvalEpoch = approvalEpoch
        self.receipts = receipts
        self.taskID = scope.taskID
        self.grant = grant
        self.provider = scope.provider
        self.ttl = ttl
        self.nowProvider = now
        self.startedAt = now()
        self.activeScope = scope
        self.planRevision = planRevision
        self.verifiedResults = verifiedResults
        var saltBytes = [UInt8](repeating: 0, count: 32)
        for idx in saltBytes.indices {
            saltBytes[idx] = UInt8.random(in: 0...255)
        }
        self.salt = Data(saltBytes)
        self.goalTag = Self.computeGoalTag(salt: self.salt, goal: goal)
    }

    public var isExpired: Bool {
        let elapsed = startedAt.duration(to: nowProvider())
        return elapsed < .zero || elapsed >= ttl
    }

    private static func computeGoalTag(salt: Data, goal: String) -> Data {
        var hasher = SHA256()
        hasher.update(data: salt)
        var length = UInt64(goal.utf8.count).littleEndian
        withUnsafeBytes(of: &length) { hasher.update(bufferPointer: $0) }
        hasher.update(data: Data(goal.utf8))
        return Data(hasher.finalize())
    }

    private func replaceSnapshot() {
        contextSnapshotID = UUID()
    }

    // MARK: - Owner Lifecycle Transitions

    /// Permanent teardown: Stop, consent revocation, provider change, task end, or fatal mismatch.
    public func purge(reason: VolatileHandleFailureReason = .authorityRevokedOrStopped) {
        purged = true
        entries.removeAll(keepingCapacity: false)
        verifiedResults.removeAll(keepingCapacity: false)
        receipts.removeAll(keepingCapacity: false)
        salt = Data(repeating: 0, count: salt.count)
        salt.removeAll(keepingCapacity: false)
        goalTag = nil
        activeWaitToken = nil
        if approvalEpoch < .max { approvalEpoch += 1 }
        lastFailureReason = reason
        replaceSnapshot()
    }

    /// Wait / reversible pause (#305): preserves entries without renewing TTL, retires approvals,
    /// and mints a fresh one-use token required to accept `continueFromWait(token:)`.
    @discardableResult
    public func beginWait() -> UUID? {
        guard !purged else { return nil }
        if isExpired {
            purge(reason: .expired)
            return nil
        }
        guard approvalEpoch < .max else {
            purge()
            return nil
        }
        paused = true
        approvalEpoch += 1
        let token = UUID()
        activeWaitToken = token
        replaceSnapshot()
        return token
    }

    /// Sets or clears the unresolved/stopped-write fence (#305).
    /// Clearing a fence never automatically resumes a paused task.
    public func setFenced(_ newValue: Bool) {
        guard !purged else { return }
        fenced = newValue
        if newValue {
            guard approvalEpoch < .max else { purge(); return }
            approvalEpoch += 1
        }
        replaceSnapshot()
    }

    /// Accepts `Continue` ONLY while paused, with the exact unused Wait token, unfenced, and unexpired.
    @discardableResult
    public func continueFromWait(token: UUID) -> VolatileHandleFailureReason? {
        guard !purged else { return .authorityRevokedOrStopped }
        if isExpired {
            purge(reason: .expired)
            return .expired
        }
        guard !fenced else {
            // Consume only a matching Continue. Replays cannot rotate the replacement.
            if paused, activeWaitToken == token {
                activeWaitToken = UUID()
                replaceSnapshot()
            }
            lastFailureReason = .fencedUnresolvedWrite
            return .fencedUnresolvedWrite
        }
        guard paused, let expected = activeWaitToken, expected == token else {
            lastFailureReason = .invalidOrReusedWaitToken
            return .invalidOrReusedWaitToken
        }
        activeWaitToken = nil
        paused = false
        replaceSnapshot()
        return nil
    }

    /// Authorized surface change under the SAME `(grant, taskID, provider)` (O2 conflict #1).
    /// Rotating `scopeID` alone preserves entries; changing `grant`, `taskID`, `provider`, or
    /// supplying an incomplete scope (e.g. AX-only without `windowID`/`displayID`) purges.
    @discardableResult
    public func switchSurface(
        to newScope: VolatileLiveScope,
        grant candidateGrant: UUID,
        correctionEpoch candidateEpoch: UInt64
    ) -> VolatileHandleFailureReason? {
        guard !purged else { return .authorityRevokedOrStopped }
        if isExpired {
            purge(reason: .expired)
            return .expired
        }
        guard candidateGrant == grant else {
            purge(reason: .grantChanged)
            return .grantChanged
        }
        guard candidateEpoch == correctionEpoch else {
            purge(reason: .correctionEpochChanged)
            return .correctionEpochChanged
        }
        guard newScope.taskID == taskID, newScope.provider == provider else {
            purge(reason: .authorityRevokedOrStopped)
            return .authorityRevokedOrStopped
        }
        guard newScope.isComplete else {
            let reason: VolatileHandleFailureReason =
                (newScope.windowID ?? 0) == 0 || (newScope.displayID ?? 0) == 0
                ? .missingWindowOrDisplayID
                : .missingOrIncompleteScope
            purge(reason: reason)
            return reason
        }
        activeScope = newScope
        replaceSnapshot()
        return nil
    }

    /// Ordinary `revise()` updates `planRevision` while keeping retained lineage dormant until
    /// explicit root-to-leaf `reground(...)`. A goal change, revision regression, or mutated/missing
    /// verified Result purges immediately (A3 `dc51e56c`).
    @discardableResult
    public func updatePlan(
        revision newRevision: UInt64,
        goal: String,
        verifiedResults updatedResults: [String: UInt64],
        receipts updatedReceipts: [String: UInt64] = [:]
    ) -> VolatileHandleFailureReason? {
        guard !purged else { return .authorityRevokedOrStopped }
        if isExpired {
            purge(reason: .expired)
            return .expired
        }
        guard newRevision >= planRevision else {
            purge(reason: .staleRevision)
            return .staleRevision
        }
        guard let goalTag, Self.computeGoalTag(salt: salt, goal: goal) == goalTag else {
            purge(reason: .goalChanged)
            return .goalChanged
        }
        for (cmdID, entry) in entries {
            guard updatedResults[cmdID] == entry.resultRevision, updatedReceipts[cmdID] == receipts[cmdID] else {
                purge(reason: .resultMissingOrRevisionMismatch)
                return .resultMissingOrRevisionMismatch
            }
        }
        planRevision = newRevision
        verifiedResults = updatedResults
        receipts = updatedReceipts
        replaceSnapshot()
        return nil
    }

    /// Every current correction (including same-goal clarifications) purges and advances
    /// both `correctionEpoch` and `approvalEpoch` (#305).
    public func applyCorrection(newRevision: UInt64, newGoal: String) {
        purged = true
        entries.removeAll(keepingCapacity: false)
        verifiedResults.removeAll(keepingCapacity: false)
        receipts.removeAll(keepingCapacity: false)
        if correctionEpoch < .max { correctionEpoch += 1 }
        if approvalEpoch < .max { approvalEpoch += 1 }
        planRevision = max(planRevision, newRevision)
        goalTag = nil
        activeWaitToken = nil
        lastFailureReason = .correctionEpochChanged
        replaceSnapshot()
        _ = newGoal // Never retain raw goal text in the purged map.
    }

    /// A4/A3 `STALE` advice leaves the active run, handles, and epochs untouched.
    public func applyStaleAdvice() {
        // Intentional no-op.
    }

    public func stop() { purge(reason: .authorityRevokedOrStopped) }
    public func revokeConsent() { purge(reason: .providerConsentDenied) }
    public func changeProvider() { purge(reason: .missingProviderRoute) }
    public func endTask() { purge(reason: .authorityRevokedOrStopped) }

    // MARK: - Async Issue, Reground, Resolve

    private func copyAnchorAvailable(_ id: UUID) -> Bool {
        !entries.values.contains { $0.anchor.anchorID == id }
    }

    /// Issues an opaque UUID handle ONLY after verified completion at the current `planRevision`,
    /// complete source/active scopes, active consent, and unique non-secure anchor validation.
    public func issue(
        cmdID: String,
        parent: String? = nil,
        anchor: VolatileFakeAnchor,
        captureGeneration: UInt64? = nil,
        layoutRevision: UInt64? = nil,
        requireMotionTuple: Bool = false,
        resolve: FakeAnchorResolver
    ) async -> VolatileHandleOutcome<UUID> {
        let context = currentContext
        if let err = precheck(context: context, expectedRevision: planRevision) {
            return .fail(err)
        }
        if (captureGeneration == nil) != (layoutRevision == nil) || (requireMotionTuple && captureGeneration == nil) {
            return .fail(.missingCaptureOrLayoutTupleForMotion)
        }
        guard !cmdID.isEmpty, entries[cmdID] == nil else {
            return .fail(.duplicateCommandOrHandle)
        }
        guard let resultRev = verifiedResults[cmdID], resultRev == planRevision else {
            return .fail(.resultMissingOrRevisionMismatch)
        }
        if let parent {
            guard let ancestor = entries[parent], ancestor.groundedRevision == planRevision else {
                return .fail(.parentMissingOrNotGrounded)
            }
            guard let previous = receipts[parent], let next = receipts[cmdID],
                  previous > 0, previous < next else {
                return .fail(.resultMissingOrRevisionMismatch)
            }
            guard copyAnchorAvailable(anchor.anchorID) else {
                return .fail(.duplicateCommandOrHandle)
            }
            let parentCheck = await verify(
                cmdID: parent,
                handle: ancestor.handle,
                source: ancestor.source,
                anchor: ancestor.anchor,
                context: context,
                captureGeneration: ancestor.captureGeneration,
                layoutRevision: ancestor.layoutRevision,
                issuingCommand: cmdID,
                resolver: resolve
            )
            if let fail = parentCheck.failureReason {
                return .fail(fail, evidence: parentCheck.evidence)
            }
            guard entries[cmdID] == nil else { return .fail(.duplicateCommandOrHandle) }
        }
        let handle = UUID()
        let check = await verify(
            cmdID: cmdID,
            handle: handle,
            source: context.scope,
            anchor: anchor,
            context: context,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            issuingCommand: cmdID,
            resolver: resolve
        )
        if let fail = check.failureReason {
            return .fail(fail, evidence: check.evidence)
        }
        // Another copy may have claimed this object during either resolver await.
        guard entries[cmdID] == nil, entries.values.allSatisfy({ $0.handle != handle }),
              parent == nil || copyAnchorAvailable(anchor.anchorID) else {
            return .fail(.duplicateCommandOrHandle)
        }
        entries[cmdID] = Entry(
            handle: handle,
            source: context.scope,
            anchor: anchor,
            parent: parent,
            resultRevision: resultRev,
            groundedRevision: planRevision,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision
        )
        return .ok(handle, evidence: check.evidence ?? .matched(handle))
    }

    /// Re-grounds retained dormant lineage root-to-leaf after ordinary `revise()`.
    /// Denied reground purges lineage (matching A3 `dc51e56c`).
    public func reground(
        cmdID: String,
        resolve: FakeAnchorResolver
    ) async -> VolatileHandleOutcome<UUID> {
        let context = currentContext
        if let err = precheck(context: context, expectedRevision: planRevision) {
            return .fail(err)
        }
        guard let entry = entries[cmdID] else {
            return .fail(.handleNotFound)
        }
        guard entry.groundedRevision < planRevision else {
            return .fail(.notGroundedForRevision)
        }
        if let parent = entry.parent {
            guard let ancestor = entries[parent], ancestor.groundedRevision == planRevision else {
                return .fail(.parentMissingOrNotGrounded)
            }
        }
        let check = await verify(
            cmdID: cmdID,
            handle: entry.handle,
            source: entry.source,
            anchor: entry.anchor,
            context: context,
            captureGeneration: entry.captureGeneration,
            layoutRevision: entry.layoutRevision,
            resolver: resolve
        )
        if let fail = check.failureReason {
            return .fail(fail, evidence: check.evidence)
        }
        guard var currentEntry = entries[cmdID], currentEntry.handle == entry.handle else {
            return .fail(.staleValidationDiscarded)
        }
        currentEntry.groundedRevision = planRevision
        entries[cmdID] = currentEntry
        return .ok(entry.handle, evidence: check.evidence ?? .matched(entry.handle))
    }

    /// Resolves a grounded handle (or its root ancestor when `original == true`).
    /// Never substitutes a newer sibling or copy.
    public func resolve(
        cmdID: String,
        original: Bool = false,
        requireMotionTuple: Bool = false,
        resolve: FakeAnchorResolver
    ) async -> VolatileHandleOutcome<UUID> {
        let context = currentContext
        if let err = precheck(context: context, expectedRevision: planRevision) {
            return .fail(err)
        }
        guard var targetCmd = Optional(cmdID), var entry = entries[targetCmd] else {
            return .fail(.handleNotFound)
        }
        guard entry.groundedRevision == planRevision else {
            return .fail(.notGroundedForRevision)
        }
        if original {
            while let parent = entry.parent {
                guard let ancestor = entries[parent] else {
                    return .fail(.parentMissingOrNotGrounded)
                }
                targetCmd = parent
                entry = ancestor
            }
        }
        if requireMotionTuple && (entry.captureGeneration == nil || entry.layoutRevision == nil) {
            return .fail(.missingCaptureOrLayoutTupleForMotion)
        }
        let check = await verify(
            cmdID: targetCmd,
            handle: entry.handle,
            source: entry.source,
            anchor: entry.anchor,
            context: context,
            captureGeneration: entry.captureGeneration,
            layoutRevision: entry.layoutRevision,
            resolver: resolve
        )
        if let fail = check.failureReason {
            return .fail(fail, evidence: check.evidence)
        }
        return .ok(entry.handle, evidence: check.evidence ?? .matched(entry.handle))
    }

    // MARK: - Internal Verification

    private func precheck(context: VolatileReferenceContext, expectedRevision: UInt64) -> VolatileHandleFailureReason? {
        if purged { return .authorityRevokedOrStopped }
        if isExpired {
            purge(reason: .expired)
            return .expired
        }
        if context.fenced { return .fencedUnresolvedWrite }
        if context.paused { return .paused }
        guard context.scope.isComplete else {
            let reason: VolatileHandleFailureReason =
                (context.scope.windowID ?? 0) == 0 || (context.scope.displayID ?? 0) == 0
                ? .missingWindowOrDisplayID
                : .missingOrIncompleteScope
            purge(reason: reason)
            return reason
        }
        if expectedRevision != planRevision { return .staleRevision }
        return nil
    }

    private func verify(
        cmdID: String,
        handle: UUID,
        source: VolatileLiveScope,
        anchor: VolatileFakeAnchor,
        context: VolatileReferenceContext,
        captureGeneration: UInt64?,
        layoutRevision: UInt64?,
        issuingCommand: String? = nil,
        resolver: FakeAnchorResolver
    ) async -> VolatileHandleOutcome<UUID> {
        guard source.isComplete else {
            purge(reason: .missingOrIncompleteScope)
            return .fail(.missingOrIncompleteScope)
        }
        guard !Task.isCancelled else { return .fail(.staleValidationDiscarded) }
        guard anchor.hasValidIdentity, anchor.bundle == source.appID,
              anchor.windowID == source.windowID, anchor.displayID == source.displayID else {
            purge(reason: .anchorMissingOrMismatched)
            return .fail(.anchorMissingOrMismatched)
        }
        let request = VolatileReferenceCheck(
            context: context,
            planRevision: context.planRevision,
            cmdID: cmdID,
            handle: handle,
            source: source,
            expectedCaptureGeneration: captureGeneration,
            expectedLayoutRevision: layoutRevision
        )
        let reply: Result<VolatileAnchorObservation?, Error>
        do {
            reply = .success(try await resolver(request))
        } catch {
            reply = .failure(error)
        }

        // A terminal owner decision takes precedence. All snapshots of this
        // registry share one non-renewing lifetime, even across a surface switch.
        guard !purged else { return .fail(.staleValidationDiscarded) }
        if isExpired {
            purge(reason: .expired)
            return .fail(.expired)
        }
        guard !Task.isCancelled, isStillCurrent(context) else {
            return .fail(.staleValidationDiscarded)
        }
        // During a copy's parent check, cmdID identifies the parent. Only the
        // issuing command tells us whether a competing issuance already won.
        // Still honor explicit permission and consent denials from a live reply.
        let superseded = issuingCommand.map { entries[$0] != nil } ?? false
        let observation: VolatileAnchorObservation?
        switch reply {
        case .success(let value):
            observation = value
        case .failure(let error):
            if !superseded && !(error is CancellationError) {
                purge(reason: .staleValidationDiscarded)
            }
            return .fail(.staleValidationDiscarded)
        }
        guard let observation else {
            guard !superseded else { return .fail(.staleValidationDiscarded) }
            let evidence = VolatileReferenceEvidence.denied(
                .anchorMissingOrMismatched,
                appPermission: false,
                providerConsent: false
            )
            purge(reason: .anchorMissingOrMismatched)
            return .fail(.anchorMissingOrMismatched, evidence: evidence)
        }

        let appOK = observation.consent.appPermissionGranted
        let company = SharingCompany(providerSpec: source.provider)
        let providerOK = company == observation.consent.sharingCompany && observation.consent.providerConsentGranted
        if observation.consent.excludedBundle || observation.consent.privateOrSecureWindow {
            let evidence = VolatileReferenceEvidence.denied(
                .excludedOrSecureContent,
                appPermission: appOK,
                providerConsent: providerOK
            )
            purge(reason: .excludedOrSecureContent)
            return .fail(.excludedOrSecureContent, evidence: evidence)
        }
        if !appOK {
            let evidence = VolatileReferenceEvidence.denied(
                .appPermissionDenied,
                appPermission: false,
                providerConsent: providerOK
            )
            purge(reason: .appPermissionDenied)
            return .fail(.appPermissionDenied, evidence: evidence)
        }
        if company == nil || observation.consent.sharingCompany == nil {
            let evidence = VolatileReferenceEvidence.denied(
                .missingProviderRoute,
                appPermission: appOK,
                providerConsent: false
            )
            purge(reason: .missingProviderRoute)
            return .fail(.missingProviderRoute, evidence: evidence)
        }
        if !providerOK {
            let evidence = VolatileReferenceEvidence.denied(
                .providerConsentDenied,
                appPermission: appOK,
                providerConsent: false
            )
            purge(reason: .providerConsentDenied)
            return .fail(.providerConsentDenied, evidence: evidence)
        }

        // Both source and active scopes must be complete and match.
        guard observation.observedSource == source,
              observation.observedActiveScope == context.scope,
              observation.observedSource.isComplete,
              observation.observedActiveScope.isComplete else {
            let evidence = VolatileReferenceEvidence.denied(
                .missingOrIncompleteScope,
                appPermission: appOK,
                providerConsent: providerOK
            )
            purge(reason: .missingOrIncompleteScope)
            return .fail(.missingOrIncompleteScope, evidence: evidence)
        }

        // Explicitly distinguish unsupported background cross-app AX source check (conflict #1).
        if case .backgroundCrossAppUnsupported = anchor.kind {
            let evidence = VolatileReferenceEvidence.denied(
                .unsupportedBackgroundCrossAppSource,
                appPermission: appOK,
                providerConsent: providerOK
            )
            purge(reason: .unsupportedBackgroundCrossAppSource)
            return .fail(.unsupportedBackgroundCrossAppSource, evidence: evidence)
        }
        if !observation.sourceReadable || observation.observedAnchor?.kind == .backgroundCrossAppUnsupported {
            let evidence = VolatileReferenceEvidence.denied(
                .unsupportedBackgroundCrossAppSource,
                appPermission: appOK,
                providerConsent: providerOK
            )
            purge(reason: .unsupportedBackgroundCrossAppSource)
            return .fail(.unsupportedBackgroundCrossAppSource, evidence: evidence)
        }

        // If native capture/layout tuple was bound (#299 delta), require exact match.
        if let expectedGen = captureGeneration, let expectedRev = layoutRevision {
            guard observation.captureGeneration == expectedGen,
                  observation.layoutRevision == expectedRev else {
                let evidence = VolatileReferenceEvidence.denied(
                    .staleRevision,
                    appPermission: appOK,
                    providerConsent: providerOK
                )
                purge(reason: .staleRevision)
                return .fail(.staleRevision, evidence: evidence)
            }
        }

        // Strict native anchor rematch: never CFEqual/anchorID alone.
        guard let observed = observation.observedAnchor,
              observed.hasValidIdentity,
              observed.anchorID == anchor.anchorID,
              observed.pid == anchor.pid,
              observed.bundle == anchor.bundle,
              observed.windowID == anchor.windowID,
              observed.displayID == anchor.displayID,
              observed.documentID == anchor.documentID,
              observed.role == anchor.role,
              observed.label == anchor.label,
              observed.enabled else {
            let evidence = VolatileReferenceEvidence.denied(
                .anchorMissingOrMismatched,
                appPermission: appOK,
                providerConsent: providerOK
            )
            purge(reason: .anchorMissingOrMismatched)
            return .fail(.anchorMissingOrMismatched, evidence: evidence)
        }
        if observed.sensitive {
            let evidence = VolatileReferenceEvidence.denied(
                .excludedOrSecureContent,
                appPermission: appOK,
                providerConsent: providerOK
            )
            purge(reason: .excludedOrSecureContent)
            return .fail(.excludedOrSecureContent, evidence: evidence)
        }
        guard observed.ancestryIDs == anchor.ancestryIDs else {
            let evidence = VolatileReferenceEvidence.denied(
                .ancestryMismatch,
                appPermission: appOK,
                providerConsent: providerOK
            )
            purge(reason: .ancestryMismatch)
            return .fail(.ancestryMismatch, evidence: evidence)
        }
        if anchor.kind == .nativeAX && observed.kind != .nativeAX {
            purge(reason: .webFrameReloadOrDrift)
            return .fail(.webFrameReloadOrDrift, evidence: .denied(
                .webFrameReloadOrDrift, appPermission: appOK, providerConsent: providerOK
            ))
        }
        if case .webControl(let expectedPath) = anchor.kind {
            guard case .webControl(let observedPath) = observed.kind,
                  expectedPath.matches(observedPath) else {
                let evidence = VolatileReferenceEvidence.denied(
                    .webFrameReloadOrDrift,
                    appPermission: appOK,
                    providerConsent: providerOK
                )
                purge(reason: .webFrameReloadOrDrift)
                return .fail(.webFrameReloadOrDrift, evidence: evidence)
            }
        }
        guard observation.siblingMatchCount == 1,
              !observed.ambiguous,
              !observed.lookAlikeConflict else {
            let evidence = VolatileReferenceEvidence.denied(
                .ambiguousOrLookAlike,
                appPermission: appOK,
                providerConsent: providerOK
            )
            purge(reason: .ambiguousOrLookAlike)
            return .fail(.ambiguousOrLookAlike, evidence: evidence)
        }

        return .ok(handle, evidence: .matched(handle, motionEligible: captureGeneration != nil && layoutRevision != nil))
    }

    private func isStillCurrent(_ context: VolatileReferenceContext) -> Bool {
        return contextSnapshotID == context.snapshotID
            && grant == context.grant
            && correctionEpoch == context.correctionEpoch
            && approvalEpoch == context.approvalEpoch
            && planRevision == context.planRevision
            && activeScope == context.scope
            && paused == context.paused
            && fenced == context.fenced
            && !paused
            && !fenced
    }
}
