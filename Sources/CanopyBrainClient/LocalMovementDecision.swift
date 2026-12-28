import CoreGraphics
import Foundation

/// Swift mirror of A3's per-use object reference revalidation (`task_references.py:ReferenceEvidence`),
/// bound to the exact target ref, scope, window, capture generation, and layout revision.
/// Requires an exact 1-to-1 unique UUID match, active app permission, and active provider consent.
/// No handle conveys input authority on its own.
public struct ObjectReferenceRevalidation: Codable, Sendable, Equatable {
    public let expectedHandle: UUID
    public let matchedHandles: [UUID]
    public let targetRef: Int
    public let scopeID: UUID
    public let windowID: UInt32
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64
    public let appPermission: Bool
    public let providerConsent: Bool

    enum CodingKeys: String, CodingKey {
        case expectedHandle = "expected_handle"
        case matchedHandles = "matched_handles"
        case targetRef = "target_ref"
        case scopeID = "scope_id"
        case windowID = "window_id"
        case captureGeneration = "capture_generation"
        case layoutRevision = "layout_revision"
        case appPermission = "app_permission"
        case providerConsent = "provider_consent"
    }

    public init(
        expectedHandle: UUID,
        matchedHandles: [UUID],
        targetRef: Int,
        scopeID: UUID,
        windowID: UInt32,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        appPermission: Bool,
        providerConsent: Bool
    ) {
        self.expectedHandle = expectedHandle
        self.matchedHandles = matchedHandles
        self.targetRef = targetRef
        self.scopeID = scopeID
        self.windowID = windowID
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.appPermission = appPermission
        self.providerConsent = providerConsent
    }

    public func isBoundAndUnique(
        expectedTargetRef: Int,
        scopeID expectedScopeID: UUID,
        windowID expectedWindowID: UInt32,
        captureGeneration expectedGeneration: UInt64,
        layoutRevision expectedLayoutRevision: UInt64
    ) -> Bool {
        expectedTargetRef > 0
            && targetRef == expectedTargetRef
            && expectedWindowID != 0
            && windowID == expectedWindowID
            && scopeID == expectedScopeID
            && captureGeneration == expectedGeneration
            && layoutRevision == expectedLayoutRevision
            && matchedHandles.count == 1
            && matchedHandles[0] == expectedHandle
    }
}

/// Bound live owner lease identity and expiry (G4-compatible shape without editing shared broker code).
public struct LiveOwnerLease: Codable, Sendable, Equatable {
    public let ownerID: String
    public let scopeID: UUID
    public let windowID: UInt32
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64
    public let issuedAt: Double
    public let expiresAt: Double
    public let isActive: Bool

    enum CodingKeys: String, CodingKey {
        case ownerID = "owner_id"
        case scopeID = "scope_id"
        case windowID = "window_id"
        case captureGeneration = "capture_generation"
        case layoutRevision = "layout_revision"
        case issuedAt = "issued_at"
        case expiresAt = "expires_at"
        case isActive = "is_active"
    }

    public init(
        ownerID: String,
        scopeID: UUID,
        windowID: UInt32,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        issuedAt: Double,
        expiresAt: Double,
        isActive: Bool
    ) {
        self.ownerID = ownerID
        self.scopeID = scopeID
        self.windowID = windowID
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.issuedAt = issuedAt
        self.expiresAt = expiresAt
        self.isActive = isActive
    }

    public func isValid(
        at now: Double,
        expectedOwnerID: String,
        scopeID expectedScopeID: UUID,
        windowID expectedWindowID: UInt32,
        captureGeneration expectedGeneration: UInt64,
        layoutRevision expectedLayoutRevision: UInt64
    ) -> Bool {
        let trimmedOwner = ownerID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedExpected = expectedOwnerID.trimmingCharacters(in: .whitespacesAndNewlines)
        return isActive
            && !trimmedOwner.isEmpty
            && !trimmedExpected.isEmpty
            && trimmedOwner == trimmedExpected
            && expectedWindowID != 0
            && windowID == expectedWindowID
            && scopeID == expectedScopeID
            && captureGeneration == expectedGeneration
            && layoutRevision == expectedLayoutRevision
            && now.isFinite
            && issuedAt.isFinite
            && expiresAt.isFinite
            && issuedAt <= now
            && now < expiresAt
    }
}

/// Explicit permission and authority snapshot for one proposed bounded local motion step.
/// All fields are required (no permissive defaults).
public struct MovementPermissionState: Codable, Sendable, Equatable {
    public let appPermissionGranted: Bool
    public let providerConsentGranted: Bool
    public let captureAuthorized: Bool
    public let authorityActive: Bool
    public let stopRequested: Bool
    public let hasUnresolvedWrite: Bool
    public let userInterventionDetected: Bool
    public let takeoverMonitorHealthy: Bool

    enum CodingKeys: String, CodingKey {
        case appPermissionGranted = "app_permission_granted"
        case providerConsentGranted = "provider_consent_granted"
        case captureAuthorized = "capture_authorized"
        case authorityActive = "authority_active"
        case stopRequested = "stop_requested"
        case hasUnresolvedWrite = "has_unresolved_write"
        case userInterventionDetected = "user_intervention_detected"
        case takeoverMonitorHealthy = "takeover_monitor_healthy"
    }

    public init(
        appPermissionGranted: Bool,
        providerConsentGranted: Bool,
        captureAuthorized: Bool,
        authorityActive: Bool,
        stopRequested: Bool,
        hasUnresolvedWrite: Bool,
        userInterventionDetected: Bool,
        takeoverMonitorHealthy: Bool
    ) {
        self.appPermissionGranted = appPermissionGranted
        self.providerConsentGranted = providerConsentGranted
        self.captureAuthorized = captureAuthorized
        self.authorityActive = authorityActive
        self.stopRequested = stopRequested
        self.hasUnresolvedWrite = hasUnresolvedWrite
        self.userInterventionDetected = userInterventionDetected
        self.takeoverMonitorHealthy = takeoverMonitorHealthy
    }
}

/// Bounds governing a single proposed local motion step during an in-flight gesture or target move.
/// Per-use UUID revalidation, paired frame+AX evidence, and frontmost window focus are unconditionally
/// mandatory (no bypass switches). Caller limits may be stricter than defaults but are capped at defaults.
public struct BoundedMotionPolicy: Codable, Sendable, Equatable {
    public static let minAllowedStepDeltaPt: Double = 1.0
    public static let maxAllowedStepDeltaPt: Double = 48.0
    public static let minAllowedTotalMotionPt: Double = 1.0
    public static let maxAllowedTotalMotionPt: Double = 600.0
    public static let minAllowedSeconds: Double = 0.05
    public static let maxAllowedFrameAgeSeconds: Double = 1.5
    public static let maxAllowedAXAgeSeconds: Double = 1.5
    public static let maxAllowedCrossModalSkewSeconds: Double = 0.75

    public let maxStepDeltaPt: Double
    public let maxTotalMotionPt: Double
    public let maxFrameAgeSeconds: Double
    public let maxAXAgeSeconds: Double
    public let maxCrossModalSkewSeconds: Double

    enum CodingKeys: String, CodingKey {
        case maxStepDeltaPt = "max_step_delta_pt"
        case maxTotalMotionPt = "max_total_motion_pt"
        case maxFrameAgeSeconds = "max_frame_age_seconds"
        case maxAXAgeSeconds = "max_ax_age_seconds"
        case maxCrossModalSkewSeconds = "max_cross_modal_skew_seconds"
    }

    public init(
        maxStepDeltaPt: Double = maxAllowedStepDeltaPt,
        maxTotalMotionPt: Double = maxAllowedTotalMotionPt,
        maxFrameAgeSeconds: Double = maxAllowedFrameAgeSeconds,
        maxAXAgeSeconds: Double = maxAllowedAXAgeSeconds,
        maxCrossModalSkewSeconds: Double = maxAllowedCrossModalSkewSeconds
    ) {
        let step = Self.bounded(maxStepDeltaPt, min: Self.minAllowedStepDeltaPt, max: Self.maxAllowedStepDeltaPt)
        let total = Self.bounded(maxTotalMotionPt, min: Self.minAllowedTotalMotionPt, max: Self.maxAllowedTotalMotionPt)
        self.maxStepDeltaPt = step
        self.maxTotalMotionPt = total
        self.maxFrameAgeSeconds = Self.bounded(maxFrameAgeSeconds, min: Self.minAllowedSeconds, max: Self.maxAllowedFrameAgeSeconds)
        self.maxAXAgeSeconds = Self.bounded(maxAXAgeSeconds, min: Self.minAllowedSeconds, max: Self.maxAllowedAXAgeSeconds)
        self.maxCrossModalSkewSeconds = Self.bounded(maxCrossModalSkewSeconds, min: Self.minAllowedSeconds, max: Self.maxAllowedCrossModalSkewSeconds)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let step = try container.decode(Double.self, forKey: .maxStepDeltaPt)
        let total = try container.decode(Double.self, forKey: .maxTotalMotionPt)
        let frameAge = try container.decode(Double.self, forKey: .maxFrameAgeSeconds)
        let axAge = try container.decode(Double.self, forKey: .maxAXAgeSeconds)
        let skew = try container.decode(Double.self, forKey: .maxCrossModalSkewSeconds)
        guard step.isFinite, step >= Self.minAllowedStepDeltaPt, step <= Self.maxAllowedStepDeltaPt,
              total.isFinite, total >= Self.minAllowedTotalMotionPt, total <= Self.maxAllowedTotalMotionPt,
              frameAge.isFinite, frameAge >= Self.minAllowedSeconds, frameAge <= Self.maxAllowedFrameAgeSeconds,
              axAge.isFinite, axAge >= Self.minAllowedSeconds, axAge <= Self.maxAllowedAXAgeSeconds,
              skew.isFinite, skew >= Self.minAllowedSeconds, skew <= Self.maxAllowedCrossModalSkewSeconds else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "BoundedMotionPolicy limits must be finite and within safe caps."
                )
            )
        }
        self.init(
            maxStepDeltaPt: step,
            maxTotalMotionPt: total,
            maxFrameAgeSeconds: frameAge,
            maxAXAgeSeconds: axAge,
            maxCrossModalSkewSeconds: skew
        )
    }

    static func bounded(_ value: Double, min lower: Double, max upper: Double) -> Double {
        guard value.isFinite, value > 0 else { return lower }
        return Swift.min(upper, Swift.max(lower, value))
    }
}

/// Proposed single bounded motion step along an already-approved local trajectory.
/// `expectedTargetRef` is mandatory (non-optional) so every step binds to an actual unique AX target.
public struct ProposedMotionStep: Sendable, Equatable {
    public let currentPoint: CGPoint
    public let nextPoint: CGPoint
    public let cumulativeTravelPt: Double
    public let expectedTargetRef: Int
    public let expectedTargetRole: String?
    public let expectedTargetLabel: String?

    public init(
        currentPoint: CGPoint,
        nextPoint: CGPoint,
        cumulativeTravelPt: Double = 0,
        expectedTargetRef: Int,
        expectedTargetRole: String? = nil,
        expectedTargetLabel: String? = nil
    ) {
        self.currentPoint = currentPoint
        self.nextPoint = nextPoint
        self.cumulativeTravelPt = cumulativeTravelPt
        self.expectedTargetRef = expectedTargetRef
        self.expectedTargetRole = expectedTargetRole
        self.expectedTargetLabel = expectedTargetLabel
    }

    public var stepDistancePt: Double {
        hypot(Double(nextPoint.x - currentPoint.x), Double(nextPoint.y - currentPoint.y))
    }
}

/// Complete local evidence bundle evaluated before allowing any bounded motion step.
/// Permission, owner lease, expected owner ID, and per-use UUID revalidation are all required (no defaults).
public struct LocalMovementInput: Sendable, Equatable {
    public let now: Double
    public let expectedOwnerID: String
    public let ownerLease: LiveOwnerLease
    public let expectedScopeID: UUID
    public let expectedScope: WindowCaptureScope
    public let observedScope: WindowCaptureScope
    public let observedDisplay: WindowDisplay?
    public let targetIsFrontmost: Bool
    public let isUnobscured: Bool
    public let axScanStatus: String
    public let axElements: [AXElementSnapshot]
    public let freshness: ObservationFreshnessState
    public let permission: MovementPermissionState
    public let referenceRevalidation: ObjectReferenceRevalidation
    public let latestVisualChange: VisualChangeReport?
    public let latestSceneNotice: SceneEventNotice?
    public let latestTargetMovement: TargetMovementState
    public let proposedStep: ProposedMotionStep
    public let lastWriteTimestamp: Double?

    public init(
        now: Double,
        expectedOwnerID: String,
        ownerLease: LiveOwnerLease,
        expectedScopeID: UUID,
        expectedScope: WindowCaptureScope,
        observedScope: WindowCaptureScope,
        observedDisplay: WindowDisplay? = nil,
        targetIsFrontmost: Bool = true,
        isUnobscured: Bool = true,
        axScanStatus: String = "complete",
        axElements: [AXElementSnapshot],
        freshness: ObservationFreshnessState,
        permission: MovementPermissionState,
        referenceRevalidation: ObjectReferenceRevalidation,
        latestVisualChange: VisualChangeReport? = nil,
        latestSceneNotice: SceneEventNotice? = nil,
        latestTargetMovement: TargetMovementState = .stationary,
        proposedStep: ProposedMotionStep,
        lastWriteTimestamp: Double? = nil
    ) {
        self.now = now
        self.expectedOwnerID = expectedOwnerID
        self.ownerLease = ownerLease
        self.expectedScopeID = expectedScopeID
        self.expectedScope = expectedScope
        self.observedScope = observedScope
        self.observedDisplay = observedDisplay
        self.targetIsFrontmost = targetIsFrontmost
        self.isUnobscured = isUnobscured
        self.axScanStatus = axScanStatus
        self.axElements = axElements
        self.freshness = freshness
        self.permission = permission
        self.referenceRevalidation = referenceRevalidation
        self.latestVisualChange = latestVisualChange
        self.latestSceneNotice = latestSceneNotice
        self.latestTargetMovement = latestTargetMovement
        self.proposedStep = proposedStep
        self.lastWriteTimestamp = lastWriteTimestamp
    }
}

/// Explicit reason why a local movement step was paused for revalidation or halted.
public enum MovementDecisionReason: String, Codable, Sendable, Equatable {
    case ready
    case stopRequested = "stop_requested"
    case userIntervention = "user_intervention"
    case authorityRevoked = "authority_revoked"
    case liveOwnerInvalid = "live_owner_invalid"
    case unresolvedWrite = "unresolved_write"
    case takeoverMonitorUnhealthy = "takeover_monitor_unhealthy"
    case permissionDenied = "permission_denied"
    case excludedBundle = "excluded_bundle"
    case secureContentDetected = "secure_content_detected"
    case scopeMismatch = "scope_mismatch"
    case displayOrScaleChanged = "display_or_scale_changed"
    case focusChanged = "focus_changed"
    case targetObscuredOrDialog = "target_obscured_or_dialog"
    case staleOrUnpairedEvidence = "stale_or_unpaired_evidence"
    case preWriteEvidence = "pre_write_evidence"
    case missedOrCoalescedEvents = "missed_or_coalesced_events"
    case targetAmbiguousOrMissing = "target_ambiguous_or_missing"
    case referenceHandleInvalid = "reference_handle_invalid"
    case visualOrEventDriftRequiresRevalidation = "visual_or_event_drift_requires_revalidation"
    case motionUnboundedOrOutOfBounds = "motion_unbounded_or_out_of_bounds"
}

/// Fail-closed G2 local movement decision.
/// Never retargets coordinates from pixels or scene events, and never replaces native precommit checks.
public enum MovementDecisionAction: String, Codable, Sendable, Equatable {
    case allowBoundedStep = "allow_bounded_step"
    case pauseAndRevalidate = "pause_and_revalidate"
    case haltAndReleaseInput = "halt_and_release_input"
}

/// Structured output of `LocalMovementDecisionEngine.evaluate`.
/// Carries closed enums and native IDs only (no free-form text serialized on wire).
public struct LocalMovementDecision: Codable, Sendable, Equatable {
    public let action: MovementDecisionAction
    public let reason: MovementDecisionReason
    public let retargetedFromPixelsOrEvents: Bool
    public let requiresNativePrecommitCheck: Bool
    public let scopeID: UUID?
    public let windowID: UInt32?
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64

    enum CodingKeys: String, CodingKey {
        case action
        case reason
        case retargetedFromPixelsOrEvents = "retargeted_from_pixels_or_events"
        case requiresNativePrecommitCheck = "requires_native_precommit_check"
        case scopeID = "scope_id"
        case windowID = "window_id"
        case captureGeneration = "capture_generation"
        case layoutRevision = "layout_revision"
    }
}

/// Pure, isolated G2 local movement decision engine.
public enum LocalMovementDecisionEngine {
    public static func evaluate(
        _ input: LocalMovementInput,
        policy: BoundedMotionPolicy = BoundedMotionPolicy(),
        privacyFilter: CapturePrivacyFilter = CapturePrivacyFilter()
    ) -> LocalMovementDecision {
        func make(
            _ action: MovementDecisionAction,
            _ reason: MovementDecisionReason
        ) -> LocalMovementDecision {
            LocalMovementDecision(
                action: action,
                reason: reason,
                retargetedFromPixelsOrEvents: false,
                requiresNativePrecommitCheck: true,
                scopeID: input.freshness.scopeID ?? input.expectedScopeID,
                windowID: input.observedScope.windowID,
                captureGeneration: input.freshness.captureGeneration,
                layoutRevision: input.freshness.layoutRevision
            )
        }

        // 1. Highest precedence: Stop, user intervention, authority revocation, live owner lease, unresolved write, monitor health.
        if input.permission.stopRequested {
            return make(.haltAndReleaseInput, .stopRequested)
        }
        if input.permission.userInterventionDetected {
            return make(.haltAndReleaseInput, .userIntervention)
        }
        if !input.permission.authorityActive {
            return make(.haltAndReleaseInput, .authorityRevoked)
        }
        guard input.ownerLease.isValid(
            at: input.now,
            expectedOwnerID: input.expectedOwnerID,
            scopeID: input.expectedScopeID,
            windowID: input.observedScope.windowID,
            captureGeneration: input.freshness.captureGeneration,
            layoutRevision: input.freshness.layoutRevision
        ) else {
            return make(.haltAndReleaseInput, .liveOwnerInvalid)
        }
        if input.permission.hasUnresolvedWrite {
            return make(.haltAndReleaseInput, .unresolvedWrite)
        }
        if !input.permission.takeoverMonitorHealthy {
            return make(.haltAndReleaseInput, .takeoverMonitorUnhealthy)
        }

        // 2. Privacy exclusions and secure content.
        guard privacyFilter.allowsWindow(bundleID: input.expectedScope.bundle),
              privacyFilter.allowsWindow(bundleID: input.observedScope.bundle) else {
            return make(.haltAndReleaseInput, .excludedBundle)
        }
        if WindowCaptureScope.containsSecureControl(in: input.axElements)
            || input.freshness.invalidationReason == .secureControlDetected
            || input.latestTargetMovement == .protectedContent {
            return make(.haltAndReleaseInput, .secureContentDetected)
        }

        // 3. Explicit app/capture/provider permissions.
        guard input.permission.appPermissionGranted,
              input.permission.providerConsentGranted,
              input.permission.captureAuthorized else {
            return make(.haltAndReleaseInput, .permissionDenied)
        }

        // 4. Scope, window identity, display/scale, and focus matching.
        guard input.expectedScope.pid > 0,
              input.expectedScope.windowID != 0,
              input.freshness.scopeID == input.expectedScopeID,
              input.freshness.windowID == input.expectedScope.windowID else {
            return make(.haltAndReleaseInput, .scopeMismatch)
        }
        if let scopeMismatch = input.expectedScope.invalidationReason(comparedTo: input.observedScope) {
            if scopeMismatch == .displayScaleChanged {
                return make(.haltAndReleaseInput, .displayOrScaleChanged)
            }
            if scopeMismatch == .windowMoved {
                return make(.pauseAndRevalidate, .scopeMismatch)
            }
            return make(.haltAndReleaseInput, .scopeMismatch)
        }
        // Frontmost window focus is unconditionally required for bounded motion.
        if !input.targetIsFrontmost {
            return make(.pauseAndRevalidate, .focusChanged)
        }
        if !input.isUnobscured {
            return make(.pauseAndRevalidate, .targetObscuredOrDialog)
        }

        // 5. Missed/coalesced events and scene invalidation notices (O1 Rule 4).
        if let notice = input.latestSceneNotice {
            switch notice.kind {
            case .scopeLost:
                return make(.haltAndReleaseInput, .scopeMismatch)
            case .unknownReread:
                return make(.pauseAndRevalidate, .missedOrCoalescedEvents)
            case .dialogAppeared:
                return make(.pauseAndRevalidate, .targetObscuredOrDialog)
            case .moved, .changed:
                return make(.pauseAndRevalidate, .visualOrEventDriftRequiresRevalidation)
            }
        }

        // 6. Multi-modal freshness, strict 4-tuple pairing, and post-write cutoff.
        switch input.freshness.status {
        case .fresh:
            break
        case .preWriteEvidence:
            return make(.pauseAndRevalidate, .preWriteEvidence)
        case .uninitialized, .unknownOwnActionInFlight, .staleFrame, .staleAX,
             .crossModalSkewExceeded, .unpairedEvidence, .invalidated:
            return make(.pauseAndRevalidate, .staleOrUnpairedEvidence)
        }
        guard input.freshness.freshForRereadOnly else {
            return make(.pauseAndRevalidate, .staleOrUnpairedEvidence)
        }
        // Recheck frame and AX evidence presence, ages, future stamps, pairing, and cross-modal skew
        // directly against decision-time `input.now`, using capped safe limits (even if decoded from JSON).
        guard input.now.isFinite,
              policy.maxFrameAgeSeconds.isFinite, policy.maxFrameAgeSeconds > 0,
              policy.maxAXAgeSeconds.isFinite, policy.maxAXAgeSeconds > 0,
              policy.maxCrossModalSkewSeconds.isFinite, policy.maxCrossModalSkewSeconds > 0 else {
            return make(.pauseAndRevalidate, .staleOrUnpairedEvidence)
        }
        let maxFrameAge = min(BoundedMotionPolicy.maxAllowedFrameAgeSeconds, policy.maxFrameAgeSeconds)
        let maxAXAge = min(BoundedMotionPolicy.maxAllowedAXAgeSeconds, policy.maxAXAgeSeconds)
        let maxSkew = min(BoundedMotionPolicy.maxAllowedCrossModalSkewSeconds, policy.maxCrossModalSkewSeconds)

        guard input.freshness.pairing == .paired,
              let frameID = input.freshness.frameIdentity,
              let axID = input.freshness.axIdentity,
              frameID.timestamp.isFinite,
              axID.timestamp.isFinite else {
            return make(.pauseAndRevalidate, .staleOrUnpairedEvidence)
        }
        let frameAge = input.now - frameID.timestamp
        let axAge = input.now - axID.timestamp
        guard frameAge.isFinite, frameAge >= 0, frameAge <= maxFrameAge,
              axAge.isFinite, axAge >= 0, axAge <= maxAXAge,
              frameID.matchesBound(
                  scopeID: input.expectedScopeID,
                  windowID: input.observedScope.windowID,
                  captureGeneration: input.freshness.captureGeneration,
                  layoutRevision: input.freshness.layoutRevision
              ),
              axID.matchesBound(
                  scopeID: input.expectedScopeID,
                  windowID: input.observedScope.windowID,
                  captureGeneration: input.freshness.captureGeneration,
                  layoutRevision: input.freshness.layoutRevision
              ),
              frameID.pairsWith(axID),
              abs(frameID.timestamp - axID.timestamp) <= maxSkew else {
            return make(.pauseAndRevalidate, .staleOrUnpairedEvidence)
        }
        if let cutoff = input.lastWriteTimestamp {
            if let frameID = input.freshness.frameIdentity,
               !frameID.satisfiesPostWriteCutoff(
                   lastWriteTimestamp: cutoff,
                   expectedScopeID: input.expectedScopeID,
                   expectedWindowID: input.expectedScope.windowID
               ) {
                return make(.pauseAndRevalidate, .preWriteEvidence)
            }
            if let axID = input.freshness.axIdentity,
               !axID.satisfiesPostWriteCutoff(
                   lastWriteTimestamp: cutoff,
                   expectedScopeID: input.expectedScopeID,
                   expectedWindowID: input.expectedScope.windowID
               ) {
                return make(.pauseAndRevalidate, .preWriteEvidence)
            }
        }

        // 7. Visual/event drift hints — NEVER automatically retarget from pixels or events.
        if let visual = input.latestVisualChange {
            switch visual.kind {
            case .unchanged, .transientAnimation:
                break
            case .unexpectedOverlayOrRegion:
                return make(.pauseAndRevalidate, .targetObscuredOrDialog)
            case .targetVisualShift, .localControlChange, .largeSceneChange:
                return make(.pauseAndRevalidate, .visualOrEventDriftRequiresRevalidation)
            }
        }
        switch input.latestTargetMovement {
        case .untracked, .stationary:
            break
        case .unknownReread:
            return make(.pauseAndRevalidate, .missedOrCoalescedEvents)
        case .occludedByDialog:
            return make(.pauseAndRevalidate, .targetObscuredOrDialog)
        case .disappeared, .outsideWindow, .ambiguousOrReplaced:
            return make(.pauseAndRevalidate, .targetAmbiguousOrMissing)
        case .protectedContent:
            return make(.haltAndReleaseInput, .secureContentDetected)
        case .movedWithinWindow, .resized, .windowShifted:
            return make(.pauseAndRevalidate, .visualOrEventDriftRequiresRevalidation)
        }

        // 8. Unconditionally mandatory per-use UUID bound to target ref, scope, window, generation, and revision.
        guard input.referenceRevalidation.appPermission,
              input.referenceRevalidation.providerConsent else {
            return make(.haltAndReleaseInput, .permissionDenied)
        }
        guard input.referenceRevalidation.isBoundAndUnique(
            expectedTargetRef: input.proposedStep.expectedTargetRef,
            scopeID: input.expectedScopeID,
            windowID: input.observedScope.windowID,
            captureGeneration: input.freshness.captureGeneration,
            layoutRevision: input.freshness.layoutRevision
        ) else {
            return make(.pauseAndRevalidate, .referenceHandleInvalid)
        }

        // 9. Mandatory unique actual AX target verification.
        let expectedRef = input.proposedStep.expectedTargetRef
        guard expectedRef > 0, input.axScanStatus == "complete" else {
            return make(.pauseAndRevalidate, .targetAmbiguousOrMissing)
        }
        let byRef = input.axElements.filter { $0.ref == expectedRef }
        guard byRef.count == 1, let matched = byRef.first, matched.enabled, matched.ambiguous != true else {
            return make(.pauseAndRevalidate, .targetAmbiguousOrMissing)
        }
        if let expectedRole = input.proposedStep.expectedTargetRole, matched.role != expectedRole {
            return make(.pauseAndRevalidate, .targetAmbiguousOrMissing)
        }
        if let expectedLabel = input.proposedStep.expectedTargetLabel {
            guard matched.label == expectedLabel else {
                return make(.pauseAndRevalidate, .targetAmbiguousOrMissing)
            }
            let sameLabelCount = input.axElements.filter { $0.label == expectedLabel && $0.role == matched.role }.count
            guard sameLabelCount == 1, !VerifiedTarget.hasLookAlike(expectedLabel, in: input.axElements) else {
                return make(.pauseAndRevalidate, .targetAmbiguousOrMissing)
            }
        }

        // 10. Bounded motion geometry checks (capped to hard maxima regardless of policy source).
        let effectiveMaxStep = BoundedMotionPolicy.bounded(
            policy.maxStepDeltaPt,
            min: BoundedMotionPolicy.minAllowedStepDeltaPt,
            max: BoundedMotionPolicy.maxAllowedStepDeltaPt
        )
        let effectiveMaxTotal = BoundedMotionPolicy.bounded(
            policy.maxTotalMotionPt,
            min: BoundedMotionPolicy.minAllowedTotalMotionPt,
            max: BoundedMotionPolicy.maxAllowedTotalMotionPt
        )
        let step = input.proposedStep
        let points = [step.currentPoint, step.nextPoint]
        guard points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }),
              step.cumulativeTravelPt.isFinite, step.cumulativeTravelPt >= 0 else {
            return make(.haltAndReleaseInput, .motionUnboundedOrOutOfBounds)
        }
        let stepDist = step.stepDistancePt
        guard stepDist.isFinite, stepDist <= effectiveMaxStep else {
            return make(.haltAndReleaseInput, .motionUnboundedOrOutOfBounds)
        }
        guard (step.cumulativeTravelPt + stepDist) <= effectiveMaxTotal else {
            return make(.haltAndReleaseInput, .motionUnboundedOrOutOfBounds)
        }
        guard input.observedScope.bounds.contains(step.currentPoint),
              input.observedScope.bounds.contains(step.nextPoint) else {
            return make(.haltAndReleaseInput, .motionUnboundedOrOutOfBounds)
        }
        if let display = input.observedDisplay {
            guard display.displayGeometry == input.expectedScope.display else {
                return make(.haltAndReleaseInput, .displayOrScaleChanged)
            }
            guard display.bounds.contains(input.observedScope.bounds),
                  display.containsPointSafely(step.currentPoint),
                  display.containsPointSafely(step.nextPoint) else {
                return make(.haltAndReleaseInput, .motionUnboundedOrOutOfBounds)
            }
        }

        return make(.allowBoundedStep, .ready)
    }
}
