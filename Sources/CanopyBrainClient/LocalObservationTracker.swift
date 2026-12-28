import CoreGraphics
import Foundation

/// O1-aligned evidence provenance tag separating offline synthetic measurements from real-device claims.
public enum ObservationEvidenceProvenance: String, Codable, Sendable, Equatable {
    case syntheticOfflineNotDeviceClaim = "synthetic_offline_not_device_claim"
}

/// Native observation identity owned by Swift (`WindowFrameStream` / `DesktopObservation`) and composed
/// strictly from existing native fields (`scopeID`, `windowID`, `captureGeneration`, `layoutRevision`,
/// `frameSeq`, and `timestamp`). Never invents new counters and never accepts Python `session.observation_id`.
public struct NativeObservationIdentity: Codable, Sendable, Equatable {
    public let scopeID: UUID
    public let windowID: UInt32
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64
    public let frameSeq: UInt32?
    public let timestamp: Double

    enum CodingKeys: String, CodingKey {
        case scopeID = "scope_id"
        case windowID = "window_id"
        case captureGeneration = "capture_generation"
        case layoutRevision = "layout_revision"
        case frameSeq = "frame_seq"
        case timestamp
    }

    public init(
        scopeID: UUID,
        windowID: UInt32,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        frameSeq: UInt32? = nil,
        timestamp: Double
    ) {
        self.scopeID = scopeID
        self.windowID = windowID
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.frameSeq = frameSeq
        self.timestamp = timestamp
    }

    /// Checks whether this single-sided identity matches the currently bound native scope tuple.
    public func matchesBound(
        scopeID expectedScopeID: UUID,
        windowID expectedWindowID: UInt32,
        captureGeneration expectedGeneration: UInt64,
        layoutRevision expectedLayoutRevision: UInt64
    ) -> Bool {
        windowID != 0
            && scopeID == expectedScopeID
            && windowID == expectedWindowID
            && captureGeneration == expectedGeneration
            && layoutRevision == expectedLayoutRevision
    }

    /// Two evidence items belong to the same paired observation only when all four binding
    /// fields match (`scopeID`, `windowID`, `captureGeneration`, `layoutRevision`).
    public func pairsWith(_ other: NativeObservationIdentity) -> Bool {
        windowID != 0 && other.windowID != 0
            && scopeID == other.scopeID
            && windowID == other.windowID
            && captureGeneration == other.captureGeneration
            && layoutRevision == other.layoutRevision
    }

    /// Post-write evidence must be strictly newer than `LiveExecutionAuthority.lastWriteTimestamp`
    /// and bound to the same scope identity.
    public func satisfiesPostWriteCutoff(
        lastWriteTimestamp: Double?,
        expectedScopeID: UUID,
        expectedWindowID: UInt32
    ) -> Bool {
        guard timestamp.isFinite, windowID != 0,
              scopeID == expectedScopeID, windowID == expectedWindowID else {
            return false
        }
        guard let lastWriteTimestamp else { return true }
        guard lastWriteTimestamp.isFinite else { return false }
        return timestamp > lastWriteTimestamp
    }
}

/// Pairing status between separately-owned AX evidence and frame evidence.
/// Any mismatch or missing side yields `.unknown` (never assumed "same").
public enum EvidencePairingStatus: String, Codable, Sendable, Equatable {
    case paired
    case unknown
}

/// Closed, ID-only scene event kind. Events are invalidation hints only:
/// they may revoke or pause, never approve, complete a task, clear an uncertain write, or retarget a write.
public enum SceneEventKind: String, Codable, Sendable, Equatable {
    case moved
    case dialogAppeared = "dialog_appeared"
    case changed
    case scopeLost = "scope_lost"
    case unknownReread = "unknown_reread"
}

/// Wire-safe, ID-only invalidation hint carrying zero text, titles, summaries, or pixels.
public struct SceneEventNotice: Codable, Sendable, Equatable {
    public let kind: SceneEventKind
    public let scopeID: UUID?
    public let windowID: UInt32?
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64
    public let frameSeq: UInt32?
    public let timestamp: Double
    public let reason: CaptureInvalidationReason?

    enum CodingKeys: String, CodingKey {
        case kind
        case scopeID = "scope_id"
        case windowID = "window_id"
        case captureGeneration = "capture_generation"
        case layoutRevision = "layout_revision"
        case frameSeq = "frame_seq"
        case timestamp
        case reason
    }

    public init(
        kind: SceneEventKind,
        scopeID: UUID?,
        windowID: UInt32?,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        frameSeq: UInt32? = nil,
        timestamp: Double,
        reason: CaptureInvalidationReason? = nil
    ) {
        self.kind = kind
        self.scopeID = scopeID
        self.windowID = windowID
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.frameSeq = frameSeq
        self.timestamp = timestamp
        self.reason = reason
    }
}

/// Configuration for local-only continuous visual and AX observation tracking.
public struct LocalObservationConfig: Codable, Sendable, Equatable {
    public static let minAllowedFrameAgeSeconds: Double = 0.1
    public static let maxAllowedFrameAgeSeconds: Double = 1.5
    public static let minAllowedAXAgeSeconds: Double = 0.1
    public static let maxAllowedAXAgeSeconds: Double = 1.5
    public static let minAllowedCrossModalSkewSeconds: Double = 0.05
    public static let maxAllowedCrossModalSkewSeconds: Double = 0.75
    public static let minAllowedOwnActionSuppressionSeconds: Double = 0.05
    public static let maxAllowedOwnActionSuppressionSeconds: Double = 2.0
    public static let minAllowedVisualSettleSeconds: Double = 0.05
    public static let maxAllowedVisualSettleSeconds: Double = 1.0
    public static let defaultVisualSettleSeconds: Double = 0.35
    public static let minAllowedTargetMoveThresholdPt: Double = 0.5
    public static let maxAllowedTargetMoveThresholdPt: Double = 2.0

    // Configuration may increase visual sensitivity, but cannot weaken the defaults.
    public static let maxAllowedCellDeltaThreshold = 20
    public static let maxAllowedMinPersistentCells = 4
    public static let maxAllowedUnexpectedRegionMinCells = 12

    public let maxFrameAgeSeconds: Double
    public let maxAXAgeSeconds: Double
    public let maxCrossModalSkewSeconds: Double
    public let maxOwnActionSuppressionSeconds: Double
    public let visualSettleSeconds: Double
    public let cellDeltaThreshold: Int
    public let stabilityTolerance: Int
    public let minPersistentCells: Int
    public let largeSceneChangeFraction: Double
    public let unexpectedRegionMinCells: Int
    public let targetMoveThresholdPt: Double
    public let blockMatchSearchRadiusCells: Int

    enum CodingKeys: String, CodingKey {
        case maxFrameAgeSeconds = "max_frame_age_seconds"
        case maxAXAgeSeconds = "max_ax_age_seconds"
        case maxCrossModalSkewSeconds = "max_cross_modal_skew_seconds"
        case maxOwnActionSuppressionSeconds = "max_own_action_suppression_seconds"
        case visualSettleSeconds = "visual_settle_seconds"
        case cellDeltaThreshold = "cell_delta_threshold"
        case stabilityTolerance = "stability_tolerance"
        case minPersistentCells = "min_persistent_cells"
        case largeSceneChangeFraction = "large_scene_change_fraction"
        case unexpectedRegionMinCells = "unexpected_region_min_cells"
        case targetMoveThresholdPt = "target_move_threshold_pt"
        case blockMatchSearchRadiusCells = "block_match_search_radius_cells"
    }

    public init(
        maxFrameAgeSeconds: Double = 1.5,
        maxAXAgeSeconds: Double = 1.5,
        maxCrossModalSkewSeconds: Double = 0.75,
        maxOwnActionSuppressionSeconds: Double = 2.0,
        visualSettleSeconds: Double = 0.35,
        cellDeltaThreshold: Int = LocalObservationConfig.maxAllowedCellDeltaThreshold,
        stabilityTolerance: Int = 6,
        minPersistentCells: Int = LocalObservationConfig.maxAllowedMinPersistentCells,
        largeSceneChangeFraction: Double = 0.35,
        unexpectedRegionMinCells: Int = LocalObservationConfig.maxAllowedUnexpectedRegionMinCells,
        targetMoveThresholdPt: Double = LocalObservationConfig.maxAllowedTargetMoveThresholdPt,
        blockMatchSearchRadiusCells: Int = 2
    ) {
        self.maxFrameAgeSeconds = Self.bounded(
            maxFrameAgeSeconds,
            min: Self.minAllowedFrameAgeSeconds,
            max: Self.maxAllowedFrameAgeSeconds
        )
        self.maxAXAgeSeconds = Self.bounded(
            maxAXAgeSeconds,
            min: Self.minAllowedAXAgeSeconds,
            max: Self.maxAllowedAXAgeSeconds
        )
        self.maxCrossModalSkewSeconds = Self.bounded(
            maxCrossModalSkewSeconds,
            min: Self.minAllowedCrossModalSkewSeconds,
            max: Self.maxAllowedCrossModalSkewSeconds
        )
        self.maxOwnActionSuppressionSeconds = Self.bounded(
            maxOwnActionSuppressionSeconds,
            min: Self.minAllowedOwnActionSuppressionSeconds,
            max: Self.maxAllowedOwnActionSuppressionSeconds
        )
        self.visualSettleSeconds = visualSettleSeconds.isFinite
            ? min(max(Self.minAllowedVisualSettleSeconds, visualSettleSeconds), Self.maxAllowedVisualSettleSeconds)
            : Self.defaultVisualSettleSeconds
        self.cellDeltaThreshold = max(1, min(Self.maxAllowedCellDeltaThreshold, cellDeltaThreshold))
        self.stabilityTolerance = max(0, min(255, stabilityTolerance))
        self.minPersistentCells = max(1, min(Self.maxAllowedMinPersistentCells, minPersistentCells))
        self.largeSceneChangeFraction = Self.bounded(largeSceneChangeFraction, min: 0.05, max: 1.0)
        self.unexpectedRegionMinCells = max(2, min(Self.maxAllowedUnexpectedRegionMinCells, unexpectedRegionMinCells))
        self.targetMoveThresholdPt = Self.bounded(
            targetMoveThresholdPt,
            min: Self.minAllowedTargetMoveThresholdPt,
            max: Self.maxAllowedTargetMoveThresholdPt
        )
        self.blockMatchSearchRadiusCells = max(1, min(4, blockMatchSearchRadiusCells))
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let maxFrameAge = try container.decode(Double.self, forKey: .maxFrameAgeSeconds)
        let maxAXAge = try container.decode(Double.self, forKey: .maxAXAgeSeconds)
        let maxSkew = try container.decode(Double.self, forKey: .maxCrossModalSkewSeconds)
        let maxOwnAction = try container.decode(Double.self, forKey: .maxOwnActionSuppressionSeconds)
        let settle = try container.decode(Double.self, forKey: .visualSettleSeconds)
        let cellDelta = try container.decode(Int.self, forKey: .cellDeltaThreshold)
        let stability = try container.decode(Int.self, forKey: .stabilityTolerance)
        let minPersistent = try container.decode(Int.self, forKey: .minPersistentCells)
        let largeFraction = try container.decode(Double.self, forKey: .largeSceneChangeFraction)
        let unexpectedMin = try container.decode(Int.self, forKey: .unexpectedRegionMinCells)
        let targetMove = try container.decode(Double.self, forKey: .targetMoveThresholdPt)
        let searchRadius = try container.decode(Int.self, forKey: .blockMatchSearchRadiusCells)
        guard maxFrameAge.isFinite, maxFrameAge >= Self.minAllowedFrameAgeSeconds, maxFrameAge <= Self.maxAllowedFrameAgeSeconds,
              maxAXAge.isFinite, maxAXAge >= Self.minAllowedAXAgeSeconds, maxAXAge <= Self.maxAllowedAXAgeSeconds,
              maxSkew.isFinite, maxSkew >= Self.minAllowedCrossModalSkewSeconds, maxSkew <= Self.maxAllowedCrossModalSkewSeconds,
              maxOwnAction.isFinite, maxOwnAction >= Self.minAllowedOwnActionSuppressionSeconds, maxOwnAction <= Self.maxAllowedOwnActionSuppressionSeconds,
              settle.isFinite, settle >= Self.minAllowedVisualSettleSeconds, settle <= Self.maxAllowedVisualSettleSeconds,
              cellDelta >= 1, cellDelta <= Self.maxAllowedCellDeltaThreshold,
              stability >= 0, stability <= 255,
              minPersistent >= 1, minPersistent <= Self.maxAllowedMinPersistentCells,
              largeFraction.isFinite, largeFraction >= 0.05, largeFraction <= 1.0,
              unexpectedMin >= 2, unexpectedMin <= Self.maxAllowedUnexpectedRegionMinCells,
              targetMove.isFinite, targetMove >= Self.minAllowedTargetMoveThresholdPt, targetMove <= Self.maxAllowedTargetMoveThresholdPt,
              searchRadius >= 1, searchRadius <= 4 else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "LocalObservationConfig limits must be finite and within safe bounds."
                )
            )
        }
        self.init(
            maxFrameAgeSeconds: maxFrameAge,
            maxAXAgeSeconds: maxAXAge,
            maxCrossModalSkewSeconds: maxSkew,
            maxOwnActionSuppressionSeconds: maxOwnAction,
            visualSettleSeconds: settle,
            cellDeltaThreshold: cellDelta,
            stabilityTolerance: stability,
            minPersistentCells: minPersistent,
            largeSceneChangeFraction: largeFraction,
            unexpectedRegionMinCells: unexpectedMin,
            targetMoveThresholdPt: targetMove,
            blockMatchSearchRadiusCells: searchRadius
        )
    }

    static func bounded(_ value: Double, min lower: Double, max upper: Double) -> Double {
        guard value.isFinite, value > 0 else { return lower }
        return Swift.min(upper, Swift.max(lower, value))
    }
}

/// Local-only downsampled grayscale frame sample. Never carries cloud JPEG payloads.
/// `layoutRevision` is explicit (never defaulted) so callers cannot forge a zero revision.
public struct LocalFrameSample: Sendable, Equatable {
    public let scopeID: UUID
    public let sequence: UInt32
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64
    public let timestamp: Double
    public let scope: WindowCaptureScope
    public let gridWidth: Int
    public let gridHeight: Int
    public let luma: [UInt8]

    public init(
        scopeID: UUID,
        sequence: UInt32,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        timestamp: Double,
        scope: WindowCaptureScope,
        gridWidth: Int = 16,
        gridHeight: Int = 16,
        luma: [UInt8]
    ) {
        self.scopeID = scopeID
        self.sequence = sequence
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.timestamp = timestamp
        self.scope = scope
        self.gridWidth = max(1, gridWidth)
        self.gridHeight = max(1, gridHeight)
        self.luma = luma
    }

    public var identity: NativeObservationIdentity {
        NativeObservationIdentity(
            scopeID: scopeID,
            windowID: scope.windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            frameSeq: sequence,
            timestamp: timestamp
        )
    }

    fileprivate func follows(_ previous: NativeObservationIdentity) -> Bool {
        guard timestamp == previous.timestamp else { return timestamp > previous.timestamp }
        guard let prior = previous.frameSeq else { return false }
        // WindowFrameStream skips zero on wrap. For a timestamp tie, accept
        // only a nonzero forward distance within half of that sequence space.
        let distance = sequence >= prior ? sequence - prior : (UInt32.max - prior) + sequence
        return distance > 0 && distance <= UInt32.max / 2
    }

    public var isValidGrid: Bool {
        luma.count == gridWidth * gridHeight && timestamp.isFinite && sequence != 0
    }

    public static func from(
        image: CGImage,
        scopeID: UUID,
        sequence: UInt32,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        timestamp: Double,
        scope: WindowCaptureScope
    ) -> LocalFrameSample {
        LocalFrameSample(
            scopeID: scopeID,
            sequence: sequence,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            timestamp: timestamp,
            scope: scope,
            gridWidth: 16,
            gridHeight: 16,
            luma: ScreenFramePipeline.lumaSample16x16(image)
        )
    }

    public static func from(
        frame: CapturedObservationFrame,
        scopeID: UUID,
        layoutRevision: UInt64
    ) -> LocalFrameSample {
        LocalFrameSample(
            scopeID: scopeID,
            sequence: frame.seq,
            captureGeneration: frame.captureGeneration,
            layoutRevision: layoutRevision,
            timestamp: frame.timestamp,
            scope: frame.scope,
            gridWidth: 16,
            gridHeight: 16,
            luma: frame.sample
        )
    }
}

/// Structured AX snapshot carrying its own separate native observation identity and timestamp.
/// `layoutRevision` is explicit (never defaulted).
public struct LocalAXObservationSnapshot: Sendable, Equatable {
    public let scopeID: UUID
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64
    public let timestamp: Double
    public let scope: WindowCaptureScope
    public let elements: [AXElementSnapshot]
    public let scanStatus: String

    public init(
        scopeID: UUID,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        timestamp: Double,
        scope: WindowCaptureScope,
        elements: [AXElementSnapshot],
        scanStatus: String = "complete"
    ) {
        self.scopeID = scopeID
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.timestamp = timestamp
        self.scope = scope
        self.elements = elements
        self.scanStatus = scanStatus
    }

    public var identity: NativeObservationIdentity {
        NativeObservationIdentity(
            scopeID: scopeID,
            windowID: scope.windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            frameSeq: nil,
            timestamp: timestamp
        )
    }
}

/// Typed local window and accessibility events replacing single-boolean stale flags.
public struct ObservationWindowEvent: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case windowMoved(bounds: CGRect, display: DisplayGeometry?)
        case windowResized(bounds: CGRect, display: DisplayGeometry?)
        case displayChanged(display: DisplayGeometry)
        case appActivated(pid: pid_t, bundleID: String)
        case windowClosed
        case windowMinimized
        case windowHidden
        case sheetOrDialogAppeared(role: String, title: String, bounds: CGRect?)
        case sheetOrDialogDismissed
        case axFocusChanged(elementRef: Int?)
        case axLayoutChanged
        case axValueChanged(elementRef: Int?)
        case eventsCoalescedOrMissed
        case secureContentDetected(detail: String)
        case stopRequested
        case consentRevoked
        case captureHeld(reason: CaptureInvalidationReason)
        /// Resumes an active hold ONLY, carrying the native `WindowFrameStream`'s post-hold generation.
        /// Never clears `.secureControlDetected`, `.scopeRevoked`, or any lost/invalidated scope.
        case captureResumed(captureGeneration: UInt64)
        case ownActionStarted
        case ownActionFinished
    }

    public let kind: Kind
    public let timestamp: Double
    public let sourcePID: pid_t
    public let sourceWindowID: UInt32?
    public let isOverlaySource: Bool

    public init(
        kind: Kind,
        timestamp: Double,
        sourcePID: pid_t,
        sourceWindowID: UInt32? = nil,
        isOverlaySource: Bool = false
    ) {
        self.kind = kind
        self.timestamp = timestamp
        self.sourcePID = sourcePID
        self.sourceWindowID = sourceWindowID
        self.isOverlaySource = isOverlaySource
    }
}

/// Local visual change category inspired by OpenCV region/block diffing and Screenpipe deduplication.
public enum VisualChangeKind: String, Codable, Sendable, Equatable {
    case unchanged
    case transientAnimation = "transient_animation"
    case localControlChange = "local_control_change"
    case targetVisualShift = "target_visual_shift"
    case unexpectedOverlayOrRegion = "unexpected_overlay_or_region"
    case largeSceneChange = "large_scene_change"
}

/// Localized visual diff summary computed entirely on-device over the luma grid.
public struct VisualChangeReport: Sendable, Equatable {
    public let kind: VisualChangeKind
    public let changedCellCount: Int
    public let persistentCellCount: Int
    public let oscillatingCellCount: Int
    public let meanNormalizedDiff: Double
    public let maxCellDelta: Int
    public let normalizedBounds: CGRect?
    public let windowPointBounds: CGRect?
    public let intersectsTrackedTarget: Bool
    public let targetROIFractionChanged: Double
    public let estimatedShiftGrid: CGVector?
    public let estimatedShiftPt: CGVector?

    public init(
        kind: VisualChangeKind,
        changedCellCount: Int,
        persistentCellCount: Int,
        oscillatingCellCount: Int,
        meanNormalizedDiff: Double,
        maxCellDelta: Int,
        normalizedBounds: CGRect?,
        windowPointBounds: CGRect?,
        intersectsTrackedTarget: Bool,
        targetROIFractionChanged: Double,
        estimatedShiftGrid: CGVector?,
        estimatedShiftPt: CGVector?
    ) {
        self.kind = kind
        self.changedCellCount = changedCellCount
        self.persistentCellCount = persistentCellCount
        self.oscillatingCellCount = oscillatingCellCount
        self.meanNormalizedDiff = meanNormalizedDiff
        self.maxCellDelta = maxCellDelta
        self.normalizedBounds = normalizedBounds
        self.windowPointBounds = windowPointBounds
        self.intersectsTrackedTarget = intersectsTrackedTarget
        self.targetROIFractionChanged = targetROIFractionChanged
        self.estimatedShiftGrid = estimatedShiftGrid
        self.estimatedShiftPt = estimatedShiftPt
    }
}

/// Multi-modal freshness state carrying separate AX and frame native identities,
/// strict 4-tuple pairing status, post-write cutoff status, and invalidation state.
///
/// `freshForRereadOnly` indicates ONLY whether cached local observation evidence is fresh enough
/// to skip an immediate re-read; it NEVER authorizes a write or replaces native precommit checks.
public struct ObservationFreshnessState: Codable, Sendable, Equatable {
    public enum Status: String, Codable, Sendable, Equatable {
        case fresh
        case uninitialized
        case unknownOwnActionInFlight = "unknown_own_action_in_flight"
        case staleFrame = "stale_frame"
        case staleAX = "stale_ax"
        case crossModalSkewExceeded = "cross_modal_skew_exceeded"
        case preWriteEvidence = "pre_write_evidence"
        case unpairedEvidence = "unpaired_evidence"
        case invalidated
    }

    public let status: Status
    public let pairing: EvidencePairingStatus
    public let invalidationReason: CaptureInvalidationReason?
    public let scopeID: UUID?
    public let windowID: UInt32?
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64
    public let frameIdentity: NativeObservationIdentity?
    public let axIdentity: NativeObservationIdentity?
    public let frameAgeSeconds: Double?
    public let axAgeSeconds: Double?
    public let crossModalSkewSeconds: Double?
    public let requiresNativePrecommitCheck: Bool
    public let freshForRereadOnly: Bool

    enum CodingKeys: String, CodingKey {
        case status
        case pairing
        case invalidationReason = "invalidation_reason"
        case scopeID = "scope_id"
        case windowID = "window_id"
        case captureGeneration = "capture_generation"
        case layoutRevision = "layout_revision"
        case frameIdentity = "frame_identity"
        case axIdentity = "ax_identity"
        case frameAgeSeconds = "frame_age_seconds"
        case axAgeSeconds = "ax_age_seconds"
        case crossModalSkewSeconds = "cross_modal_skew_seconds"
        case requiresNativePrecommitCheck = "requires_native_precommit_check"
        case freshForRereadOnly = "fresh_for_reread_only"
    }
}

/// Tracked UI target state observed locally for invalidation/movement detection.
/// Never replaces fresh native pre-write checks (`ManipulationDispatch.ready()`, `GeneralAction` precommit).
public struct TrackedTargetState: Sendable, Equatable {
    public let targetID: String
    public let axRef: Int
    public let role: String
    public let label: String
    public let initialFrame: CGRect
    public let currentFrame: CGRect
    public let normalizedFrameInWindow: CGRect
    public let scopeID: UUID
    public let windowID: UInt32
    public let lastVerifiedTimestamp: Double

    public init(
        targetID: String,
        axRef: Int,
        role: String,
        label: String,
        initialFrame: CGRect,
        currentFrame: CGRect,
        normalizedFrameInWindow: CGRect,
        scopeID: UUID,
        windowID: UInt32,
        lastVerifiedTimestamp: Double
    ) {
        self.targetID = targetID
        self.axRef = axRef
        self.role = role
        self.label = label
        self.initialFrame = initialFrame
        self.currentFrame = currentFrame
        self.normalizedFrameInWindow = normalizedFrameInWindow
        self.scopeID = scopeID
        self.windowID = windowID
        self.lastVerifiedTimestamp = lastVerifiedTimestamp
    }
}

/// Source that detected a target movement hint.
public enum TargetMovementSource: String, Codable, Sendable, Equatable {
    case ax
    case visualEstimate = "visual_estimate"
    case windowEvent = "window_event"
}

/// Classification of tracked target movement or loss.
/// All movement classifications are invalidation/re-read hints only; they never retarget a write.
public enum TargetMovementState: Sendable, Equatable {
    case untracked
    case stationary
    case movedWithinWindow(delta: CGVector, observedFrame: CGRect, source: TargetMovementSource)
    case resized(observedFrame: CGRect)
    case windowShifted(windowDelta: CGVector, newWindowBounds: CGRect, projectedTargetFrame: CGRect)
    case occludedByDialog(bounds: CGRect?)
    case disappeared
    case outsideWindow
    case ambiguousOrReplaced
    case protectedContent
    case unknownReread
}

/// Local routing decision for an incoming frame, AX snapshot, or window event.
/// Matches O1 Rule 4 & 7: scene events are invalidation hints only and never authorize writes.
public enum LocalEscalationRoute: Sendable, Equatable {
    case ignoreLocal
    case observeUpdated
    case recheckAXLocal
    case escalateSemantic(reason: String)
    case invalidateAndBlock(CaptureInvalidationReason)

    public var authorizesWrite: Bool { false }
}

/// Structured local-only result emitted by `LocalObservationTracker` for every ingested signal.
/// `localSummary` is local diagnostic text only and is never serialized onto wire notices.
public struct LocalObservationDecision: Sendable, Equatable {
    public let route: LocalEscalationRoute
    public let sceneNotice: SceneEventNotice?
    public let captureGeneration: UInt64
    public let layoutRevision: UInt64
    public let freshness: ObservationFreshnessState
    public let visualChange: VisualChangeReport?
    public let targetMovement: TargetMovementState
    public let localSummary: String

    public init(
        route: LocalEscalationRoute,
        sceneNotice: SceneEventNotice?,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        freshness: ObservationFreshnessState,
        visualChange: VisualChangeReport?,
        targetMovement: TargetMovementState,
        localSummary: String
    ) {
        self.route = route
        self.sceneNotice = sceneNotice
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.freshness = freshness
        self.visualChange = visualChange
        self.targetMovement = targetMovement
        self.localSummary = localSummary
    }
}

/// Runtime counters for local deduplication, invalidation, and stale drops.
public struct LocalObservationMetrics: Codable, Sendable, Equatable {
    public let framesIngested: Int
    public let framesDeduplicated: Int
    public let transientAnimationsIgnored: Int
    public let observationUpdates: Int
    public let axRechecksRequested: Int
    public let semanticEscalations: Int
    public let invalidations: Int
    public let staleFramesDropped: Int
    public let staleAXDropped: Int
    public let excludedBundleDrops: Int
    public let overlayEventsIgnored: Int
    public let ownActionEventsDeferred: Int

    enum CodingKeys: String, CodingKey {
        case framesIngested = "frames_ingested"
        case framesDeduplicated = "frames_deduplicated"
        case transientAnimationsIgnored = "transient_animations_ignored"
        case observationUpdates = "observation_updates"
        case axRechecksRequested = "ax_rechecks_requested"
        case semanticEscalations = "semantic_escalations"
        case invalidations
        case staleFramesDropped = "stale_frames_dropped"
        case staleAXDropped = "stale_ax_dropped"
        case excludedBundleDrops = "excluded_bundle_drops"
        case overlayEventsIgnored = "overlay_events_ignored"
        case ownActionEventsDeferred = "own_action_events_deferred"
    }
}

/// Synthetic offline latency report explicitly separated from real macOS device latency claims.
public struct SyntheticLatencyReport: Codable, Sendable, Equatable {
    public let operation: String
    public let provenance: ObservationEvidenceProvenance
    public let iterations: Int
    public let p50Ms: Double?
    public let p95Ms: Double?
    public let p99Ms: Double?
    public let maxMs: Double?

    enum CodingKeys: String, CodingKey {
        case operation
        case provenance
        case iterations
        case p50Ms = "p50_ms"
        case p95Ms = "p95_ms"
        case p99Ms = "p99_ms"
        case maxMs = "max_ms"
    }

    public static func measure(
        operation: String,
        iterations: Int,
        body: () -> Void
    ) -> SyntheticLatencyReport {
        let count = max(1, iterations)
        var samples: [Double?] = []
        samples.reserveCapacity(count)
        let clock = ContinuousClock()
        for _ in 0..<count {
            let start = clock.now
            body()
            let elapsed = clock.now - start
            let ms = Double(elapsed.components.seconds) * 1_000.0
                + Double(elapsed.components.attoseconds) / 1e15
            samples.append(ms)
        }
        return SyntheticLatencyReport(
            operation: operation,
            provenance: .syntheticOfflineNotDeviceClaim,
            iterations: count,
            p50Ms: TelemetrySpanMath.nearestRankPercentile(samples, percentile: 50),
            p95Ms: TelemetrySpanMath.nearestRankPercentile(samples, percentile: 95),
            p99Ms: TelemetrySpanMath.nearestRankPercentile(samples, percentile: 99),
            maxMs: TelemetrySpanMath.nearestRankPercentile(samples, percentile: 100)
        )
    }
}

/// Pure on-device visual change analyzer over downsampled luma grids.
public enum LocalVisualChangeAnalyzer {
    public static func analyze(
        baseline: [UInt8],
        previous: [UInt8]?,
        current: [UInt8],
        gridWidth: Int,
        gridHeight: Int,
        windowBounds: CGRect,
        trackedTargetNormalizedRect: CGRect?,
        config: LocalObservationConfig
    ) -> VisualChangeReport {
        let totalCells = gridWidth * gridHeight
        guard totalCells > 0, baseline.count == totalCells, current.count == totalCells else {
            return VisualChangeReport(
                kind: .unchanged,
                changedCellCount: 0,
                persistentCellCount: 0,
                oscillatingCellCount: 0,
                meanNormalizedDiff: 0,
                maxCellDelta: 0,
                normalizedBounds: nil,
                windowPointBounds: nil,
                intersectsTrackedTarget: false,
                targetROIFractionChanged: 0,
                estimatedShiftGrid: nil,
                estimatedShiftPt: nil
            )
        }

        var totalDiff = 0
        var maxDelta = 0
        var changedCells = 0
        var persistentCells = 0
        var oscillatingCells = 0

        var minCol = gridWidth
        var maxCol = -1
        var minRow = gridHeight
        var maxRow = -1

        let targetCellRect = trackedTargetNormalizedRect.flatMap {
            cellBounds(forNormalizedRect: $0, gridWidth: gridWidth, gridHeight: gridHeight)
        }
        var targetTotalCells = 0
        var targetPersistentCells = 0
        if let r = targetCellRect {
            targetTotalCells = max(1, (r.maxCol - r.minCol + 1) * (r.maxRow - r.minRow + 1))
        }

        for row in 0..<gridHeight {
            let rowOffset = row * gridWidth
            for col in 0..<gridWidth {
                let idx = rowOffset + col
                let deltaFromBase = abs(Int(current[idx]) - Int(baseline[idx]))
                totalDiff += deltaFromBase
                if deltaFromBase > maxDelta { maxDelta = deltaFromBase }

                guard deltaFromBase >= config.cellDeltaThreshold else { continue }
                changedCells += 1

                let isPersistent: Bool
                if let previous, previous.count == totalCells {
                    let deltaFromPrev = abs(Int(current[idx]) - Int(previous[idx]))
                    isPersistent = deltaFromPrev <= config.stabilityTolerance
                } else {
                    isPersistent = false
                }

                if isPersistent {
                    persistentCells += 1
                    if col < minCol { minCol = col }
                    if col > maxCol { maxCol = col }
                    if row < minRow { minRow = row }
                    if row > maxRow { maxRow = row }
                    if let r = targetCellRect,
                       col >= r.minCol, col <= r.maxCol, row >= r.minRow, row <= r.maxRow {
                        targetPersistentCells += 1
                    }
                } else {
                    oscillatingCells += 1
                }
            }
        }

        let meanDiff = Double(totalDiff) / Double(totalCells * 255)
        let normBounds: CGRect?
        let ptBounds: CGRect?
        if maxCol >= minCol && maxRow >= minRow {
            let nx = Double(minCol) / Double(gridWidth)
            let ny = Double(minRow) / Double(gridHeight)
            let nw = Double(maxCol - minCol + 1) / Double(gridWidth)
            let nh = Double(maxRow - minRow + 1) / Double(gridHeight)
            let rect = CGRect(x: nx, y: ny, width: nw, height: nh)
            normBounds = rect
            ptBounds = CGRect(
                x: windowBounds.minX + rect.minX * windowBounds.width,
                y: windowBounds.minY + rect.minY * windowBounds.height,
                width: rect.width * windowBounds.width,
                height: rect.height * windowBounds.height
            )
        } else {
            normBounds = nil
            ptBounds = nil
        }

        let targetFraction = targetTotalCells > 0 ? Double(targetPersistentCells) / Double(targetTotalCells) : 0
        let intersectsTarget = targetPersistentCells > 0

        var shiftGrid: CGVector?
        var shiftPt: CGVector?
        if intersectsTarget, let r = targetCellRect {
            if let estimated = estimateBlockShift(
                baseline: baseline,
                current: current,
                gridWidth: gridWidth,
                gridHeight: gridHeight,
                roi: r,
                searchRadius: config.blockMatchSearchRadiusCells
            ) {
                shiftGrid = estimated
                shiftPt = CGVector(
                    dx: estimated.dx / Double(gridWidth) * Double(windowBounds.width),
                    dy: estimated.dy / Double(gridHeight) * Double(windowBounds.height)
                )
            }
        }

        let persistentFraction = Double(persistentCells) / Double(totalCells)
        let kind: VisualChangeKind
        if changedCells == 0 {
            kind = .unchanged
        } else if persistentCells < config.minPersistentCells {
            kind = oscillatingCells > 0 ? .transientAnimation : .unchanged
        } else if persistentFraction >= config.largeSceneChangeFraction {
            kind = .largeSceneChange
        } else if shiftGrid != nil {
            kind = .targetVisualShift
        } else if !intersectsTarget && persistentCells >= config.unexpectedRegionMinCells {
            kind = .unexpectedOverlayOrRegion
        } else if intersectsTarget && targetFraction >= 0.5 {
            kind = .targetVisualShift
        } else {
            kind = .localControlChange
        }

        return VisualChangeReport(
            kind: kind,
            changedCellCount: changedCells,
            persistentCellCount: persistentCells,
            oscillatingCellCount: oscillatingCells,
            meanNormalizedDiff: meanDiff,
            maxCellDelta: maxDelta,
            normalizedBounds: normBounds,
            windowPointBounds: ptBounds,
            intersectsTrackedTarget: intersectsTarget,
            targetROIFractionChanged: targetFraction,
            estimatedShiftGrid: shiftGrid,
            estimatedShiftPt: shiftPt
        )
    }

    private struct CellRect {
        let minCol: Int
        let maxCol: Int
        let minRow: Int
        let maxRow: Int
    }

    private static func cellBounds(
        forNormalizedRect rect: CGRect,
        gridWidth: Int,
        gridHeight: Int
    ) -> CellRect? {
        guard !rect.isEmpty, !rect.isNull, !rect.isInfinite else { return nil }
        let clampedMinX = max(0.0, min(1.0, Double(rect.minX)))
        let clampedMaxX = max(0.0, min(1.0, Double(rect.maxX)))
        let clampedMinY = max(0.0, min(1.0, Double(rect.minY)))
        let clampedMaxY = max(0.0, min(1.0, Double(rect.maxY)))
        guard clampedMaxX > clampedMinX, clampedMaxY > clampedMinY else { return nil }
        let minCol = max(0, min(gridWidth - 1, Int(floor(clampedMinX * Double(gridWidth)))))
        let maxCol = max(minCol, min(gridWidth - 1, Int(ceil(clampedMaxX * Double(gridWidth))) - 1))
        let minRow = max(0, min(gridHeight - 1, Int(floor(clampedMinY * Double(gridHeight)))))
        let maxRow = max(minRow, min(gridHeight - 1, Int(ceil(clampedMaxY * Double(gridHeight))) - 1))
        return CellRect(minCol: minCol, maxCol: maxCol, minRow: minRow, maxRow: maxRow)
    }

    private static func estimateBlockShift(
        baseline: [UInt8],
        current: [UInt8],
        gridWidth: Int,
        gridHeight: Int,
        roi: CellRect,
        searchRadius: Int
    ) -> CGVector? {
        let roiCells = (roi.maxCol - roi.minCol + 1) * (roi.maxRow - roi.minRow + 1)
        guard roiCells >= 2 else { return nil }

        func sad(dx: Int, dy: Int) -> Int? {
            guard roi.minCol + dx >= 0, roi.maxCol + dx < gridWidth,
                  roi.minRow + dy >= 0, roi.maxRow + dy < gridHeight else {
                return nil
            }
            var sum = 0
            for row in roi.minRow...roi.maxRow {
                let baseRow = row * gridWidth
                let shiftedRow = (row + dy) * gridWidth
                for col in roi.minCol...roi.maxCol {
                    sum += abs(Int(current[shiftedRow + col + dx]) - Int(baseline[baseRow + col]))
                }
            }
            return sum
        }

        guard let zeroSAD = sad(dx: 0, dy: 0), zeroSAD > 0 else { return nil }
        var bestSAD = zeroSAD
        var bestOffset: (dx: Int, dy: Int) = (0, 0)

        for dy in -searchRadius...searchRadius {
            for dx in -searchRadius...searchRadius where !(dx == 0 && dy == 0) {
                guard let candidate = sad(dx: dx, dy: dy) else { continue }
                if candidate < bestSAD {
                    bestSAD = candidate
                    bestOffset = (dx, dy)
                }
            }
        }

        guard bestOffset != (0, 0) else { return nil }
        let meanBestError = Double(bestSAD) / Double(roiCells)
        let improvementRatio = Double(bestSAD) / Double(zeroSAD)
        guard meanBestError <= 12.0 && improvementRatio <= 0.55 else { return nil }
        return CGVector(dx: Double(bestOffset.dx), dy: Double(bestOffset.dy))
    }
}

/// Isolated G1 local continuous observation state machine aligned with O1 shared contracts.
///
/// Key ownership & fail-closed invariants:
/// 1. `WindowFrameStream` alone owns `captureGeneration` and `layoutRevision`. This tracker NEVER
///    increments either counter; on layout drift or invalidation it clears both AX and frame
///    identities and awaits native recovery/rebind via `bind(...)` with the stream's real values.
/// 2. AX and frame evidence carry separate `NativeObservationIdentity` values, checked even when
///    one-sided. Stale/mismatched AX snapshots are rejected before any target mutation.
/// 3. Frames and AX are blocked while invalidated. `captureResumed(captureGeneration:)` may lift
///    an active hold ONLY (`isHeld && invalidationReason == .captureHeld && !isRevoked`), never
///    `.secureControlDetected`, `.scopeRevoked`, or lost scope.
/// 4. `ownAction` suppression is time-bounded, marks freshness unknown meanwhile, and clears on Stop/invalidation.
public struct LocalObservationTracker: Sendable {
    private struct ScopeWindowKey: Hashable, Sendable {
        let scopeID: UUID
        let windowID: UInt32
    }

    private struct HighWaterTuple: Sendable, Equatable {
        var maxGeneration: UInt64
        var maxLayoutRevision: UInt64
    }

    public let config: LocalObservationConfig
    public let ownOverlayPID: pid_t?
    public private(set) var privacyFilter: CapturePrivacyFilter
    public private(set) var boundScopeID: UUID?
    public private(set) var boundScope: WindowCaptureScope?
    public private(set) var captureGeneration: UInt64 = 0
    public private(set) var layoutRevision: UInt64 = 0
    public private(set) var isHeld: Bool = false
    public private(set) var isRevoked: Bool = false
    public private(set) var invalidationReason: CaptureInvalidationReason?
    public private(set) var trackedTarget: TrackedTargetState?
    public private(set) var lastTargetMovement: TargetMovementState = .untracked
    public private(set) var activeDialogBounds: CGRect?
    public private(set) var lastFrameIdentity: NativeObservationIdentity?
    public private(set) var lastAXIdentity: NativeObservationIdentity?

    private var baselineLuma: [UInt8] = []
    private var previousLuma: [UInt8]?
    private var gridWidth: Int = 16
    private var gridHeight: Int = 16
    private var ownActionStartedAt: Double?
    private var deferredOwnActionNotice: Bool = false
    private var requiresRereadAfterMissedEvents: Bool = false
    // Recovery belongs to the affected binding, even across A → B → A.
    private var pendingWindowPairs: Set<ScopeWindowKey> = []
    private var currentWindowKey: ScopeWindowKey? {
        guard let boundScopeID, let boundScope else { return nil }
        return ScopeWindowKey(scopeID: boundScopeID, windowID: boundScope.windowID)
    }
    private var gridResetAXCutoff: Double?
    private var minimumEvidenceTimestamp: Double?
    private var boundAt: Double?
    private var latestEvidenceReceivedAt: Double?
    private var invalidatedDuringHold: CaptureInvalidationReason?
    private var retiredHighWater: [ScopeWindowKey: HighWaterTuple] = [:]
    private var pendingVisualChange: (sample: LocalFrameSample, report: VisualChangeReport, firstSeenAt: Double)?

    private var framesIngestedCount = 0
    private var framesDeduplicatedCount = 0
    private var transientAnimationsIgnoredCount = 0
    private var observationUpdatesCount = 0
    private var axRechecksRequestedCount = 0
    private var semanticEscalationsCount = 0
    private var invalidationsCount = 0
    private var staleFramesDroppedCount = 0
    private var staleAXDroppedCount = 0
    private var excludedBundleDropsCount = 0
    private var overlayEventsIgnoredCount = 0
    private var ownActionEventsDeferredCount = 0

    public init(
        config: LocalObservationConfig = LocalObservationConfig(),
        privacyFilter: CapturePrivacyFilter = CapturePrivacyFilter(),
        ownOverlayPID: pid_t? = nil
    ) {
        self.config = config
        self.privacyFilter = privacyFilter
        self.ownOverlayPID = ownOverlayPID
    }

    public var metrics: LocalObservationMetrics {
        LocalObservationMetrics(
            framesIngested: framesIngestedCount,
            framesDeduplicated: framesDeduplicatedCount,
            transientAnimationsIgnored: transientAnimationsIgnoredCount,
            observationUpdates: observationUpdatesCount,
            axRechecksRequested: axRechecksRequestedCount,
            semanticEscalations: semanticEscalationsCount,
            invalidations: invalidationsCount,
            staleFramesDropped: staleFramesDroppedCount,
            staleAXDropped: staleAXDroppedCount,
            excludedBundleDrops: excludedBundleDropsCount,
            overlayEventsIgnored: overlayEventsIgnoredCount,
            ownActionEventsDeferred: ownActionEventsDeferredCount
        )
    }

    public var hasRetainedLumaBytes: Bool {
        !baselineLuma.isEmpty || previousLuma != nil
    }

    public var isOwnActionInFlight: Bool {
        ownActionStartedAt != nil
    }

    /// Binds or rebinds the tracker to one consented, privacy-permitted window scope using the exact
    /// native `scopeID`, `captureGeneration`, and `layoutRevision` owned by `WindowFrameStream`.
    @discardableResult
    public mutating func bind(
        scopeID: UUID,
        scope: WindowCaptureScope,
        captureGeneration: UInt64,
        layoutRevision: UInt64,
        now: Double
    ) -> LocalObservationDecision {
        guard scope.pid > 0, scope.windowID != 0, !scope.bounds.isEmpty,
              !scope.bounds.isNull, !scope.bounds.isInfinite, scope.display != nil, now.isFinite else {
            return invalidate(reason: .windowAmbiguousOrMissing, now: now, summary: "Rejected invalid window scope")
        }
        guard privacyFilter.allowsWindow(bundleID: scope.bundle) else {
            excludedBundleDropsCount += 1
            return invalidate(reason: .scopeRevoked, now: now, revoke: true, summary: "Excluded bundle \(scope.bundle)")
        }
        // Enforce monotonic native high-water per (scopeID, windowID).
        // Never allow an older or equal bind to undo Stop/revocation/invalidation or erase a cutoff.
        let key = ScopeWindowKey(scopeID: scopeID, windowID: scope.windowID)
        if let high = retiredHighWater[key] {
            let nonRegressing = captureGeneration >= high.maxGeneration && layoutRevision >= high.maxLayoutRevision
            let strictlyNewer = captureGeneration > high.maxGeneration || layoutRevision > high.maxLayoutRevision
            guard nonRegressing && strictlyNewer else {
                let reason: CaptureInvalidationReason = isRevoked ? .scopeRevoked : (invalidationReason ?? .staleGeneration)
                invalidationsCount += 1
                return decision(
                    .invalidateAndBlock(reason),
                    notice: makeNotice(.scopeLost, timestamp: now, reason: reason),
                    now: now,
                    visual: nil,
                    summary: "Refused non-monotonic rebind (\(captureGeneration)/\(layoutRevision)) below retired high-water (\(high.maxGeneration)/\(high.maxLayoutRevision))"
                )
            }
        }
        if let existingScopeID = boundScopeID,
           let existingScope = boundScope,
           existingScopeID == scopeID,
           existingScope.windowID == scope.windowID,
           captureGeneration == self.captureGeneration,
           layoutRevision == self.layoutRevision,
           (isRevoked || isHeld || invalidationReason != nil || minimumEvidenceTimestamp != nil) {
            let reason: CaptureInvalidationReason = isRevoked ? .scopeRevoked : (invalidationReason ?? .staleGeneration)
            invalidationsCount += 1
            return decision(
                .invalidateAndBlock(reason),
                notice: makeNotice(.scopeLost, timestamp: now, reason: reason),
                now: now,
                visual: nil,
                summary: "Refused same-tuple rebind while revoked, held, invalidated, or under cutoff"
            )
        }
        clearEvidenceAndLuma()
        clearOwnActionSuppression()
        self.boundScopeID = scopeID
        self.boundScope = scope
        self.captureGeneration = captureGeneration
        self.layoutRevision = layoutRevision
        self.boundAt = now
        latestEvidenceReceivedAt = now
        recordHighWater(scopeID: scopeID, windowID: scope.windowID, captureGeneration: captureGeneration, layoutRevision: layoutRevision)
        isHeld = false
        isRevoked = false
        invalidationReason = nil
        invalidatedDuringHold = nil
        trackedTarget = nil
        lastTargetMovement = .untracked
        activeDialogBounds = nil
        // A native bind establishes identity. Only complete AX can satisfy a pending reread.
        if let existingMin = minimumEvidenceTimestamp {
            minimumEvidenceTimestamp = max(existingMin, now)
        }
        observationUpdatesCount += 1
        return decision(
            .observeUpdated,
            notice: nil,
            now: now,
            visual: nil,
            summary: "Bound local observer to wid=\(scope.windowID) gen=\(captureGeneration) rev=\(layoutRevision)"
        )
    }

    /// Starts observing a specific AX control inside the bound window for movement/invalidation detection.
    @discardableResult
    public mutating func trackTarget(
        id: String,
        element: AXElementSnapshot,
        timestamp: Double
    ) -> TargetMovementState {
        guard let scope = boundScope, let scopeID = boundScopeID,
              !isRevoked, !isHeld, invalidationReason == nil else {
            lastTargetMovement = .untracked
            return .untracked
        }
        guard !WindowCaptureScope.containsSecureControl(in: [element]) else {
            _ = invalidate(reason: .secureControlDetected, now: timestamp, summary: "Refused to track secure control")
            lastTargetMovement = .protectedContent
            return .protectedContent
        }
        guard let rect = rect(from: element.frame), scope.bounds.contains(rect) else {
            lastTargetMovement = .outsideWindow
            return .outsideWindow
        }
        let norm = normalize(rect: rect, in: scope.bounds)
        trackedTarget = TrackedTargetState(
            targetID: id,
            axRef: element.ref,
            role: element.role,
            label: element.label,
            initialFrame: rect,
            currentFrame: rect,
            normalizedFrameInWindow: norm,
            scopeID: scopeID,
            windowID: scope.windowID,
            lastVerifiedTimestamp: timestamp
        )
        lastTargetMovement = .stationary
        return .stationary
    }

    package mutating func clearTrackedTarget() {
        trackedTarget = nil
        lastTargetMovement = .untracked
    }

    /// Evaluates separate AX and frame freshness, one-sided and paired identity checks,
    /// cross-modal skew, own-action unknown state, and optional post-write cutoff.
    public func freshness(
        now: Double,
        afterWriteTimestamp lastWriteTimestamp: Double? = nil
    ) -> ObservationFreshnessState {
        let pairing = currentPairingStatus()
        let frameAge = lastFrameIdentity.map { now - $0.timestamp }
        let axAge = lastAXIdentity.map { now - $0.timestamp }
        let skew = crossModalSkew()

        func makeState(
            _ status: ObservationFreshnessState.Status,
            pairingOverride: EvidencePairingStatus? = nil,
            reason: CaptureInvalidationReason? = nil,
            freshForRereadOnly: Bool = false
        ) -> ObservationFreshnessState {
            ObservationFreshnessState(
                status: status,
                pairing: pairingOverride ?? pairing,
                invalidationReason: reason,
                scopeID: boundScopeID,
                windowID: boundScope?.windowID,
                captureGeneration: captureGeneration,
                layoutRevision: layoutRevision,
                frameIdentity: lastFrameIdentity,
                axIdentity: lastAXIdentity,
                frameAgeSeconds: frameAge,
                axAgeSeconds: axAge,
                crossModalSkewSeconds: skew,
                requiresNativePrecommitCheck: true,
                freshForRereadOnly: freshForRereadOnly
            )
        }

        if let reason = invalidationReason {
            return makeState(.invalidated, pairingOverride: .unknown, reason: reason)
        }
        if isRevoked {
            return makeState(.invalidated, pairingOverride: .unknown, reason: .scopeRevoked)
        }
        if isHeld {
            return makeState(.invalidated, pairingOverride: .unknown, reason: .captureHeld)
        }
        if requiresRereadAfterMissedEvents ||
            (pairing != .paired && currentWindowKey.map(pendingWindowPairs.contains) == true) {
            return makeState(.invalidated, pairingOverride: .unknown, reason: .staleGeneration)
        }
        if let startedAt = ownActionStartedAt {
            let maxOwnAction = min(LocalObservationConfig.maxAllowedOwnActionSuppressionSeconds, config.maxOwnActionSuppressionSeconds)
            if !now.isFinite || !startedAt.isFinite || !maxOwnAction.isFinite || now < startedAt || (now - startedAt) > maxOwnAction {
                return makeState(.invalidated, pairingOverride: .unknown, reason: .staleGeneration)
            }
            return makeState(.unknownOwnActionInFlight, pairingOverride: .unknown)
        }
        // Any pending unconfirmed visual change (>= minPersistentCells) immediately pauses
        // freshness at the tracker boundary until it reverts, confirms, or settles + rereads AX.
        if pendingVisualChange != nil {
            return makeState(.invalidated, pairingOverride: .unknown, reason: .staleGeneration)
        }
        guard let boundScope, let boundScopeID, now.isFinite else {
            return makeState(.uninitialized, pairingOverride: .unknown)
        }
        guard lastFrameIdentity != nil || lastAXIdentity != nil else {
            return makeState(.uninitialized, pairingOverride: .unknown)
        }

        let maxFrameAge = min(LocalObservationConfig.maxAllowedFrameAgeSeconds, config.maxFrameAgeSeconds)
        let maxAXAge = min(LocalObservationConfig.maxAllowedAXAgeSeconds, config.maxAXAgeSeconds)
        let maxSkew = min(LocalObservationConfig.maxAllowedCrossModalSkewSeconds, config.maxCrossModalSkewSeconds)

        // One-sided and paired native identity checks.
        if let frameID = lastFrameIdentity {
            guard frameID.matchesBound(
                scopeID: boundScopeID,
                windowID: boundScope.windowID,
                captureGeneration: captureGeneration,
                layoutRevision: layoutRevision
            ) else {
                return makeState(.unpairedEvidence, pairingOverride: .unknown)
            }
            if let minTS = minimumEvidenceTimestamp, frameID.timestamp <= minTS {
                return makeState(.staleFrame, pairingOverride: .unknown)
            }
            guard let frameAge, frameAge.isFinite, frameAge >= 0, maxFrameAge.isFinite, frameAge <= maxFrameAge else {
                return makeState(.staleFrame, pairingOverride: .unknown)
            }
            if !frameID.satisfiesPostWriteCutoff(
                lastWriteTimestamp: lastWriteTimestamp,
                expectedScopeID: boundScopeID,
                expectedWindowID: boundScope.windowID
            ) {
                return makeState(.preWriteEvidence, pairingOverride: .unknown)
            }
        }

        if let axID = lastAXIdentity {
            guard axID.matchesBound(
                scopeID: boundScopeID,
                windowID: boundScope.windowID,
                captureGeneration: captureGeneration,
                layoutRevision: layoutRevision
            ) else {
                return makeState(.unpairedEvidence, pairingOverride: .unknown)
            }
            if let minTS = minimumEvidenceTimestamp, axID.timestamp <= minTS {
                return makeState(.staleAX, pairingOverride: .unknown)
            }
            guard let axAge, axAge.isFinite, axAge >= 0, maxAXAge.isFinite, axAge <= maxAXAge else {
                return makeState(.staleAX, pairingOverride: .unknown)
            }
            if !axID.satisfiesPostWriteCutoff(
                lastWriteTimestamp: lastWriteTimestamp,
                expectedScopeID: boundScopeID,
                expectedWindowID: boundScope.windowID
            ) {
                return makeState(.preWriteEvidence, pairingOverride: .unknown)
            }
        }

        if lastFrameIdentity != nil && lastAXIdentity != nil {
            guard pairing == .paired else {
                return makeState(.unpairedEvidence, pairingOverride: .unknown)
            }
            guard let skew, skew.isFinite, maxSkew.isFinite, skew <= maxSkew else {
                return makeState(.crossModalSkewExceeded, pairingOverride: .unknown)
            }
        }

        return makeState(.fresh, freshForRereadOnly: true)
    }

    /// Ingests a local synthetic or ScreenCaptureKit luma grid without encoding or transmitting cloud frames.
    @discardableResult
    public mutating func ingestFrame(_ sample: LocalFrameSample, now: Double) -> LocalObservationDecision {
        framesIngestedCount += 1
        expireOwnActionIfTimedOut(now: now)

        guard privacyFilter.allowsWindow(bundleID: sample.scope.bundle) else {
            excludedBundleDropsCount += 1
            return invalidate(reason: .scopeRevoked, now: now, revoke: true, summary: "Dropped frame from excluded bundle \(sample.scope.bundle)")
        }
        guard !isRevoked else {
            staleFramesDroppedCount += 1
            return decision(.invalidateAndBlock(.scopeRevoked), notice: makeNotice(.scopeLost, timestamp: now, reason: .scopeRevoked), now: now, visual: nil, summary: "Blocked frame while revoked")
        }
        guard !isHeld else {
            staleFramesDroppedCount += 1
            return decision(.invalidateAndBlock(.captureHeld), notice: makeNotice(.scopeLost, timestamp: now, reason: .captureHeld), now: now, visual: nil, summary: "Blocked frame while held")
        }
        if let activeInvalidation = invalidationReason {
            staleFramesDroppedCount += 1
            return decision(
                .invalidateAndBlock(activeInvalidation),
                notice: makeNotice(.scopeLost, frameSeq: sample.sequence, timestamp: now, reason: activeInvalidation),
                now: now,
                visual: nil,
                summary: "Blocked frame while invalidated (\(activeInvalidation.rawValue)); awaiting native recovery/rebind"
            )
        }
        guard let boundScope, let boundScopeID else {
            staleFramesDroppedCount += 1
            return decision(.invalidateAndBlock(.windowAmbiguousOrMissing), notice: makeNotice(.scopeLost, timestamp: now, reason: .windowAmbiguousOrMissing), now: now, visual: nil, summary: "Blocked frame with no bound scope")
        }
        guard sample.isValidGrid, now.isFinite else {
            staleFramesDroppedCount += 1
            return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Dropped malformed frame sample")
        }
        guard sample.identity.matchesBound(
            scopeID: boundScopeID,
            windowID: boundScope.windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision
        ) else {
            staleFramesDroppedCount += 1
            return decision(
                .invalidateAndBlock(.staleGeneration),
                notice: makeNotice(.unknownReread, frameSeq: sample.sequence, timestamp: now, reason: .staleGeneration),
                now: now,
                visual: nil,
                summary: "Dropped frame with mismatched native identity"
            )
        }
        if let mismatch = boundScope.invalidationReason(comparedTo: sample.scope) {
            return invalidate(reason: mismatch, now: now, revoke: mismatch == .scopeRevoked, summary: "Frame scope mismatch: \(mismatch.rawValue)")
        }
        if let minTS = minimumEvidenceTimestamp, sample.timestamp <= minTS {
            staleFramesDroppedCount += 1
            return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Dropped pre-resume frame")
        }
        if let prevFrame = lastFrameIdentity, !sample.follows(prevFrame) {
            staleFramesDroppedCount += 1
            return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Dropped out-of-order frame")
        }
        let age = now - sample.timestamp
        let maxFrameAge = min(LocalObservationConfig.maxAllowedFrameAgeSeconds, config.maxFrameAgeSeconds)
        if !age.isFinite || age < 0 || !maxFrameAge.isFinite || age > maxFrameAge {
            staleFramesDroppedCount += 1
            return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Dropped expired frame")
        }

        lastFrameIdentity = sample.identity
        latestEvidenceReceivedAt = max(latestEvidenceReceivedAt ?? now, now)

        if baselineLuma.isEmpty || gridWidth != sample.gridWidth || gridHeight != sample.gridHeight {
            let discardedChange = pendingVisualChange != nil
            pendingVisualChange = nil
            baselineLuma = sample.luma
            previousLuma = sample.luma
            gridWidth = sample.gridWidth
            gridHeight = sample.gridHeight
            observationUpdatesCount += 1
            if discardedChange {
                // The reset frame is usable, but cannot confirm or refute the old grid's pixels.
                // Fence AX alone so a static screen need not produce another frame.
                // A regressed delivery cannot make the discarded AX sample eligible again.
                gridResetAXCutoff = max(gridResetAXCutoff ?? now, latestEvidenceReceivedAt ?? now)
                lastAXIdentity = nil
                requiresRereadAfterMissedEvents = true
                axRechecksRequestedCount += 1
                return decision(.recheckAXLocal, notice: makeNotice(.unknownReread, timestamp: now),
                                now: now, visual: nil, summary: "Grid reset discarded a pending change, reread AX")
            }
            return decision(.observeUpdated, notice: nil, now: now, visual: nil, summary: "Established local visual baseline seq=\(sample.sequence)")
        }

        let report = LocalVisualChangeAnalyzer.analyze(
            baseline: baselineLuma,
            previous: previousLuma,
            current: sample.luma,
            gridWidth: sample.gridWidth,
            gridHeight: sample.gridHeight,
            windowBounds: boundScope.bounds,
            trackedTargetNormalizedRect: trackedTarget?.normalizedFrameInWindow,
            config: config
        )
        previousLuma = sample.luma

        switch report.kind {
        case .unchanged:
            pendingVisualChange = nil
            framesDeduplicatedCount += 1
            return decision(.ignoreLocal, notice: nil, now: now, visual: report, summary: "Deduplicated static frame locally")

        case .transientAnimation:
            // When WindowFrameCache deduplicates static frames after a single-frame dialog/change,
            // no second matching sample arrives. Keep a pending record so checkPendingVisualChange(now:)
            // promotes it once settled, while oscillating spinners reset firstSeenAt on each new frame.
            if report.changedCellCount >= config.minPersistentCells {
                pendingVisualChange = (sample: sample, report: report, firstSeenAt: now)
            } else {
                pendingVisualChange = nil
            }
            transientAnimationsIgnoredCount += 1
            return decision(.ignoreLocal, notice: nil, now: now, visual: report, summary: "Buffered unconfirmed visual change pending settle or next frame")

        case .localControlChange:
            pendingVisualChange = nil
            baselineLuma = sample.luma
            requireFreshAXReread(now: now)
            axRechecksRequestedCount += 1
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.changed, frameSeq: sample.sequence, timestamp: now),
                now: now,
                visual: report,
                summary: "Localized persistent control change; recheck AX locally"
            )

        case .targetVisualShift:
            pendingVisualChange = nil
            baselineLuma = sample.luma
            if let shiftPt = report.estimatedShiftPt, let target = trackedTarget {
                let shiftedFrame = target.currentFrame.offsetBy(dx: shiftPt.dx, dy: shiftPt.dy)
                lastTargetMovement = boundScope.bounds.contains(shiftedFrame)
                    ? .movedWithinWindow(delta: shiftPt, observedFrame: shiftedFrame, source: .visualEstimate)
                    : .outsideWindow
            }
            requireFreshAXReread(now: now)
            axRechecksRequestedCount += 1
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.moved, frameSeq: sample.sequence, timestamp: now),
                now: now,
                visual: report,
                summary: "Target ROI shifted visually; re-read AX before any write"
            )

        case .unexpectedOverlayOrRegion:
            pendingVisualChange = nil
            baselineLuma = sample.luma
            requireFreshAXReread(now: now)
            semanticEscalationsCount += 1
            return decision(
                .escalateSemantic(reason: "unexpected_visual_region"),
                notice: makeNotice(.dialogAppeared, frameSeq: sample.sequence, timestamp: now),
                now: now,
                visual: report,
                summary: "Unexpected persistent visual region detected; invalidate/re-read on demand"
            )

        case .largeSceneChange:
            pendingVisualChange = nil
            baselineLuma = sample.luma
            requireFreshAXReread(now: now)
            semanticEscalationsCount += 1
            return decision(
                .escalateSemantic(reason: "large_scene_change"),
                notice: makeNotice(.changed, frameSeq: sample.sequence, timestamp: now),
                now: now,
                visual: report,
                summary: "Large persistent scene change; re-observe on demand"
            )
        }
    }

    /// Promotes a single-frame unconfirmed visual change when upstream deduplication
    /// (`WindowFrameCache.admit` / `.idle`) suppresses the confirming duplicate frame and
    /// `config.visualSettleSeconds` have elapsed with no newer differing frame.
    @discardableResult
    public mutating func checkPendingVisualChange(now: Double) -> LocalObservationDecision? {
        let settleSeconds = min(LocalObservationConfig.maxAllowedVisualSettleSeconds, config.visualSettleSeconds)
        guard !isRevoked, !isHeld, invalidationReason == nil,
              let boundScope, let pending = pendingVisualChange,
              now.isFinite, pending.firstSeenAt.isFinite, settleSeconds.isFinite,
              (now - pending.firstSeenAt).isFinite,
              (now - pending.firstSeenAt) >= settleSeconds else {
            return nil
        }
        pendingVisualChange = nil
        let settled = LocalVisualChangeAnalyzer.analyze(
            baseline: baselineLuma,
            previous: pending.sample.luma,
            current: pending.sample.luma,
            gridWidth: pending.sample.gridWidth,
            gridHeight: pending.sample.gridHeight,
            windowBounds: boundScope.bounds,
            trackedTargetNormalizedRect: trackedTarget?.normalizedFrameInWindow,
            config: config
        )
        baselineLuma = pending.sample.luma
        previousLuma = pending.sample.luma
        guard settled.kind != .unchanged && settled.kind != .transientAnimation else {
            return nil
        }
        requireFreshAXReread(now: now)
        switch settled.kind {
        case .unexpectedOverlayOrRegion:
            semanticEscalationsCount += 1
            return decision(
                .escalateSemantic(reason: "unexpected_visual_region"),
                notice: makeNotice(.dialogAppeared, frameSeq: pending.sample.sequence, timestamp: now),
                now: now,
                visual: settled,
                summary: "Settled single-frame visual region detected after deduplication; re-read on demand"
            )
        case .largeSceneChange:
            semanticEscalationsCount += 1
            return decision(
                .escalateSemantic(reason: "large_scene_change"),
                notice: makeNotice(.changed, frameSeq: pending.sample.sequence, timestamp: now),
                now: now,
                visual: settled,
                summary: "Settled single-frame large scene change detected; re-read on demand"
            )
        case .targetVisualShift:
            if let shiftPt = settled.estimatedShiftPt, let target = trackedTarget {
                let shiftedFrame = target.currentFrame.offsetBy(dx: shiftPt.dx, dy: shiftPt.dy)
                lastTargetMovement = boundScope.bounds.contains(shiftedFrame)
                    ? .movedWithinWindow(delta: shiftPt, observedFrame: shiftedFrame, source: .visualEstimate)
                    : .outsideWindow
            }
            axRechecksRequestedCount += 1
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.moved, frameSeq: pending.sample.sequence, timestamp: now),
                now: now,
                visual: settled,
                summary: "Settled single-frame target visual shift; re-read AX before any write"
            )
        case .localControlChange:
            axRechecksRequestedCount += 1
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.changed, frameSeq: pending.sample.sequence, timestamp: now),
                now: now,
                visual: settled,
                summary: "Settled single-frame control change; re-read AX locally"
            )
        case .unchanged, .transientAnimation:
            return nil
        }
    }

    /// Ingests a local AX snapshot with its own native identity.
    /// Rejects stale, pre-move, pre-resume, or mismatched-identity AX BEFORE any target mutation.
    @discardableResult
    public mutating func ingestAXSnapshot(_ snapshot: LocalAXObservationSnapshot, now: Double) -> LocalObservationDecision {
        expireOwnActionIfTimedOut(now: now)

        guard privacyFilter.allowsWindow(bundleID: snapshot.scope.bundle) else {
            excludedBundleDropsCount += 1
            return invalidate(reason: .scopeRevoked, now: now, revoke: true, summary: "Blocked AX snapshot for excluded bundle")
        }
        guard !isRevoked else {
            staleAXDroppedCount += 1
            return decision(.invalidateAndBlock(.scopeRevoked), notice: makeNotice(.scopeLost, timestamp: now, reason: .scopeRevoked), now: now, visual: nil, summary: "Blocked AX snapshot while revoked")
        }
        guard !isHeld else {
            staleAXDroppedCount += 1
            return decision(.invalidateAndBlock(.captureHeld), notice: makeNotice(.scopeLost, timestamp: now, reason: .captureHeld), now: now, visual: nil, summary: "Blocked AX snapshot while held")
        }
        if let activeInvalidation = invalidationReason {
            staleAXDroppedCount += 1
            return decision(
                .invalidateAndBlock(activeInvalidation),
                notice: makeNotice(.scopeLost, timestamp: now, reason: activeInvalidation),
                now: now,
                visual: nil,
                summary: "Blocked AX snapshot while invalidated (\(activeInvalidation.rawValue)); awaiting native rebind"
            )
        }
        if WindowCaptureScope.containsSecureControl(in: snapshot.elements) {
            lastTargetMovement = .protectedContent
            return invalidate(reason: .secureControlDetected, now: now, summary: "Secure control detected in AX snapshot")
        }
        guard let boundScope, let boundScopeID else {
            staleAXDroppedCount += 1
            return invalidate(reason: .windowAmbiguousOrMissing, now: now, summary: "AX snapshot arrived without bound scope")
        }

        // Strict native identity check (even one-sided) BEFORE mutating lastAXIdentity or trackedTarget.
        guard snapshot.identity.matchesBound(
            scopeID: boundScopeID,
            windowID: boundScope.windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision
        ) else {
            staleAXDroppedCount += 1
            return decision(
                .invalidateAndBlock(.staleGeneration),
                notice: makeNotice(.unknownReread, timestamp: now, reason: .staleGeneration),
                now: now,
                visual: nil,
                summary: "Rejected stale/mismatched AX snapshot before target mutation"
            )
        }

        // Reject pre-resume, out-of-order, future, or expired AX BEFORE mutating target.
        guard snapshot.timestamp.isFinite, now.isFinite else {
            staleAXDroppedCount += 1
            return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Rejected non-finite AX timestamp")
        }
        if snapshot.timestamp <= max(minimumEvidenceTimestamp ?? -.infinity, gridResetAXCutoff ?? -.infinity) {
            staleAXDroppedCount += 1
            return decision(
                .invalidateAndBlock(.staleGeneration),
                notice: makeNotice(.unknownReread, timestamp: now, reason: .staleGeneration),
                now: now,
                visual: nil,
                summary: "Rejected pre-cutoff AX snapshot before target mutation"
            )
        }
        if let prevAX = lastAXIdentity, snapshot.timestamp < prevAX.timestamp {
            staleAXDroppedCount += 1
            return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Rejected out-of-order AX snapshot")
        }
        let age = now - snapshot.timestamp
        let maxAXAge = min(LocalObservationConfig.maxAllowedAXAgeSeconds, config.maxAXAgeSeconds)
        if !age.isFinite || age < 0 || !maxAXAge.isFinite || age > maxAXAge {
            staleAXDroppedCount += 1
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.unknownReread, timestamp: now, reason: .staleGeneration),
                now: now,
                visual: nil,
                summary: "Rejected expired AX snapshot before target mutation"
            )
        }

        // If window geometry or display drifted in AX, invalidate and await native WindowFrameStream rebind.
        // Never invent or increment captureGeneration/layoutRevision here.
        if let mismatch = boundScope.invalidationReason(comparedTo: snapshot.scope) {
            return invalidate(
                reason: mismatch,
                now: now,
                revoke: mismatch == .scopeRevoked,
                summary: "AX scope mismatch (\(mismatch.rawValue)); invalidated awaiting native rebind"
            )
        }

        // Reject incomplete/partial AX scans BEFORE recording lastAXIdentity or clearing reread state.
        // A partial AX scan must NEVER pair with a frame or appear fresh.
        guard snapshot.scanStatus == "complete" else {
            lastAXIdentity = nil
            requiresRereadAfterMissedEvents = true
            staleAXDroppedCount += 1
            axRechecksRequestedCount += 1
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.unknownReread, timestamp: now),
                now: now,
                visual: nil,
                summary: "Rejected partial AX scan (\(snapshot.scanStatus)); cannot pair or verify target"
            )
        }

        lastAXIdentity = snapshot.identity
        gridResetAXCutoff = nil
        latestEvidenceReceivedAt = max(latestEvidenceReceivedAt ?? now, now)
        requiresRereadAfterMissedEvents = false

        if let target = trackedTarget {
            let matching = snapshot.elements.filter { $0.ref == target.axRef }
            guard matching.count == 1, let current = matching.first else {
                let sameLabelExists = snapshot.elements.contains { $0.label == target.label && $0.role == target.role }
                lastTargetMovement = sameLabelExists ? .ambiguousOrReplaced : .disappeared
                axRechecksRequestedCount += 1
                return decision(
                    .recheckAXLocal,
                    notice: makeNotice(.changed, timestamp: now),
                    now: now,
                    visual: nil,
                    summary: "Tracked target missing or replaced in AX"
                )
            }
            guard current.role == target.role, current.label == target.label, current.enabled else {
                lastTargetMovement = .ambiguousOrReplaced
                axRechecksRequestedCount += 1
                return decision(
                    .recheckAXLocal,
                    notice: makeNotice(.changed, timestamp: now),
                    now: now,
                    visual: nil,
                    summary: "Tracked target role/label/enabled state changed"
                )
            }
            guard let newFrame = rect(from: current.frame), boundScope.bounds.contains(newFrame) else {
                lastTargetMovement = .outsideWindow
                axRechecksRequestedCount += 1
                return decision(
                    .recheckAXLocal,
                    notice: makeNotice(.moved, timestamp: now),
                    now: now,
                    visual: nil,
                    summary: "Tracked target moved outside window bounds"
                )
            }

            let dx = newFrame.minX - target.currentFrame.minX
            let dy = newFrame.minY - target.currentFrame.minY
            let dw = abs(newFrame.width - target.currentFrame.width)
            let dh = abs(newFrame.height - target.currentFrame.height)
            let movedDistance = hypot(dx, dy)

            trackedTarget = TrackedTargetState(
                targetID: target.targetID,
                axRef: target.axRef,
                role: target.role,
                label: target.label,
                initialFrame: target.initialFrame,
                currentFrame: newFrame,
                normalizedFrameInWindow: normalize(rect: newFrame, in: boundScope.bounds),
                scopeID: target.scopeID,
                windowID: boundScope.windowID,
                lastVerifiedTimestamp: snapshot.timestamp
            )

            if movedDistance >= config.targetMoveThresholdPt {
                lastTargetMovement = .movedWithinWindow(
                    delta: CGVector(dx: dx, dy: dy),
                    observedFrame: newFrame,
                    source: .ax
                )
                axRechecksRequestedCount += 1
                return decision(
                    .recheckAXLocal,
                    notice: makeNotice(.moved, timestamp: now),
                    now: now,
                    visual: nil,
                    summary: "Tracked AX target moved; native pre-write recheck required"
                )
            } else if dw >= config.targetMoveThresholdPt || dh >= config.targetMoveThresholdPt {
                lastTargetMovement = .resized(observedFrame: newFrame)
                axRechecksRequestedCount += 1
                return decision(
                    .recheckAXLocal,
                    notice: makeNotice(.changed, timestamp: now),
                    now: now,
                    visual: nil,
                    summary: "Tracked AX target resized; native pre-write recheck required"
                )
            } else {
                lastTargetMovement = .stationary
            }
        }

        observationUpdatesCount += 1
        return decision(.observeUpdated, notice: nil, now: now, visual: nil, summary: "AX observation recorded")
    }

    /// Ingests a typed local window/AX event.
    /// Never increments `captureGeneration` or `layoutRevision`; invalidates and awaits native rebind.
    @discardableResult
    public mutating func ingestWindowEvent(_ event: ObservationWindowEvent, now: Double) -> LocalObservationDecision {
        if event.isOverlaySource {
            switch event.kind {
            case .stopRequested, .consentRevoked, .captureHeld, .secureContentDetected, .appActivated:
                // Safety, Stop, revocation, and privacy events from Canopy's own HUD/overlay MUST NEVER be ignored.
                break
            default:
                overlayEventsIgnoredCount += 1
                return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Ignored Canopy overlay event")
            }
        }

        // WindowFrameStream stamps frames as Date wall time minus the host-clock
        // sample age. The caller must supply frame, AX, event and delivery times
        // in a single clock domain for these comparisons to be meaningful.
        // Delayed events are valid, but delivery cannot precede the event or a
        // previously accepted read. Never persist an untrusted event time as a cutoff.
        let lastRead = max(latestEvidenceReceivedAt ?? -.infinity, minimumEvidenceTimestamp ?? -.infinity)
        let floor = max(lastRead, ownActionStartedAt ?? -.infinity)
        let clockValid = now.isFinite && now >= floor && event.timestamp.isFinite && event.timestamp <= now
        if !clockValid, !isHeld, !isRevoked, invalidationReason == nil, boundScope != nil {
            let needsRebind: Bool
            switch event.kind {
            case .axFocusChanged, .axLayoutChanged, .axValueChanged,
                 .sheetOrDialogAppeared, .sheetOrDialogDismissed:
                needsRebind = matchesBoundWindow(event)
            case .eventsCoalescedOrMissed, .ownActionStarted, .ownActionFinished:
                needsRebind = true
            default:
                // Stop, hold, consent and other lifecycle events retain their own semantics.
                needsRebind = false
            }
            if needsRebind {
                requiresRereadAfterMissedEvents = true
                return invalidate(reason: .staleGeneration, now: floor,
                                  summary: "Unreliable window notice clock, native rebind required")
            }
        }
        expireOwnActionIfTimedOut(now: now)

        switch event.kind {
        case .ownActionStarted:
            guard now.isFinite else {
                return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Ignored ownActionStarted with non-finite time")
            }
            ownActionStartedAt = now
            deferredOwnActionNotice = false
            return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Own action started; freshness unknown while bounded suppression is active")

        case .ownActionFinished:
            let hadDeferred = deferredOwnActionNotice
            clearOwnActionSuppression()
            // Clear prior evidence, require a fresh complete AX read, and advance the cutoff
            // so pre-action, during-action, or frame-only reads cannot appear fresh.
            clearEvidenceAndLuma()
            requiresRereadAfterMissedEvents = true
            advanceMinimumEvidenceTimestamp(now)
            if hadDeferred {
                axRechecksRequestedCount += 1
                return decision(
                    .recheckAXLocal,
                    notice: makeNotice(.changed, timestamp: now),
                    now: now,
                    visual: nil,
                    summary: "Cleared pre-action evidence and flushed deferred AX notice after own action"
                )
            }
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.unknownReread, timestamp: now),
                now: now,
                visual: nil,
                summary: "Own action finished; cleared prior evidence and awaiting fresh post-action read"
            )

        case .stopRequested:
            return invalidate(reason: .scopeRevoked, now: now, revoke: true, summary: "Stop requested; cleared own-action suppression and revoked scope")

        case .eventsCoalescedOrMissed:
            requireFreshWindowEvidence(now: now)
            lastTargetMovement = .unknownReread
            axRechecksRequestedCount += 1
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.unknownReread, timestamp: now, reason: .staleGeneration),
                now: now,
                visual: nil,
                summary: "Missed or coalesced scene events; state is unknown and requires fresh native re-read"
            )

        case .consentRevoked:
            return invalidate(reason: .scopeRevoked, now: now, revoke: true, summary: "Consent revoked")

        case .captureHeld(let reason):
            retireBindingIfBound()
            clearEvidenceAndLuma()
            clearOwnActionSuppression()
            advanceMinimumEvidenceTimestamp(now)
            isHeld = true
            if invalidationReason == nil {
                invalidationReason = reason
            }
            invalidationsCount += 1
            return decision(
                .invalidateAndBlock(invalidationReason ?? reason),
                notice: makeNotice(.scopeLost, timestamp: now, reason: invalidationReason ?? reason),
                now: now,
                visual: nil,
                summary: "Capture held: \((invalidationReason ?? reason).rawValue)"
            )

        case .captureResumed(let nativePostHoldGeneration):
            // Resume hold ONLY — never clear secure content, revoked scope, lost scope, or a move that happened during the hold.
            if let holdInvalidation = invalidatedDuringHold {
                isHeld = false
                invalidationReason = holdInvalidation
                return decision(
                    .invalidateAndBlock(holdInvalidation),
                    notice: makeNotice(.scopeLost, timestamp: now, reason: holdInvalidation),
                    now: now,
                    visual: nil,
                    summary: "Refused captureResumed: window invalidated during hold (\(holdInvalidation.rawValue)); native rebind required"
                )
            }
            guard isHeld, !isRevoked, invalidationReason == .captureHeld, boundScope != nil, clockValid else {
                let activeReason = invalidationReason ?? (isRevoked ? .scopeRevoked : .windowAmbiguousOrMissing)
                return decision(
                    .invalidateAndBlock(activeReason),
                    notice: makeNotice(.scopeLost, timestamp: now, reason: activeReason),
                    now: now,
                    visual: nil,
                    summary: "Refused captureResumed: cannot lift non-hold invalidation (\(activeReason.rawValue))"
                )
            }
            guard nativePostHoldGeneration > captureGeneration else {
                return decision(
                    .invalidateAndBlock(.staleGeneration),
                    notice: makeNotice(.unknownReread, timestamp: now, reason: .staleGeneration),
                    now: now,
                    visual: nil,
                    summary: "Refused captureResumed: native post-hold generation must advance past \(captureGeneration)"
                )
            }
            clearEvidenceAndLuma()
            clearOwnActionSuppression()
            isHeld = false
            invalidationReason = nil
            captureGeneration = nativePostHoldGeneration
            if let sid = boundScopeID, let scope = boundScope {
                recordHighWater(scopeID: sid, windowID: scope.windowID, captureGeneration: nativePostHoldGeneration, layoutRevision: layoutRevision)
            }
            advanceMinimumEvidenceTimestamp(now)
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.unknownReread, timestamp: now),
                now: now,
                visual: nil,
                summary: "Hold resumed at native generation \(nativePostHoldGeneration); awaiting fresh post-resume evidence"
            )

        case .secureContentDetected(let detail):
            lastTargetMovement = .protectedContent
            return invalidate(reason: .secureControlDetected, now: now, summary: "Secure content detected: \(detail)")

        case .appActivated(let pid, let bundleID):
            if let ownOverlayPID, ownOverlayPID > 0, pid == ownOverlayPID {
                overlayEventsIgnoredCount += 1
                return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Ignored activation of verified own overlay PID")
            }
            if !privacyFilter.allowsWindow(bundleID: bundleID) {
                excludedBundleDropsCount += 1
                return invalidate(reason: .scopeRevoked, now: now, revoke: true, summary: "Switched to excluded app \(bundleID)")
            }
            if let boundScope, pid != boundScope.pid || bundleID != boundScope.bundle {
                return invalidate(reason: .scopeRevoked, now: now, revoke: true, summary: "User switched applications to \(bundleID)")
            }
            return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Bound app re-activated")

        case .windowClosed, .windowMinimized, .windowHidden:
            guard matchesBoundWindow(event) else {
                return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Ignored unrelated window lifecycle event")
            }
            return invalidate(reason: .windowAmbiguousOrMissing, now: now, summary: "Bound window closed, minimized, or hidden")

        case .displayChanged(let display):
            guard let boundScope else {
                return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Ignored display event without bound scope")
            }
            if let currentDisplay = boundScope.display,
               currentDisplay.hasMixedScaleOrDisplayChange(comparedTo: display) {
                return invalidate(reason: .displayScaleChanged, now: now, summary: "Display or backing scale changed")
            }
            return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Display geometry unchanged")

        case .windowMoved(let newBounds, let newDisplay), .windowResized(let newBounds, let newDisplay):
            guard matchesBoundWindow(event), let boundScope else {
                return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Ignored unrelated window geometry event")
            }
            let effectiveDisplay = newDisplay ?? boundScope.display
            if let currentDisplay = boundScope.display, let effectiveDisplay,
               currentDisplay.hasMixedScaleOrDisplayChange(comparedTo: effectiveDisplay) {
                return invalidate(reason: .displayScaleChanged, now: now, summary: "Window moved across mixed-scale display")
            }
            // Ignore duplicate geometry ONLY while actively bound and
            // unblocked, with a finite timestamp and matching display. Never lift hold/Stop/invalidation.
            if !isHeld && !isRevoked && invalidationReason == nil
                && event.timestamp.isFinite
                && effectiveDisplay == boundScope.display {
                if WindowPlacement.matches(newBounds, boundScope.bounds) {
                    return decision(
                        .ignoreLocal,
                        notice: nil,
                        now: now,
                        visual: nil,
                        summary: "Ignored late/duplicate window geometry event matching current bound scope"
                    )
                }
                if let boundAt = self.boundAt, event.timestamp < boundAt {
                    // The scope and samples may predate this move. Keep the stream's tuple.
                    requireFreshWindowEvidence(now: now)
                    axRechecksRequestedCount += 1
                    return decision(
                        .recheckAXLocal,
                        notice: makeNotice(.unknownReread, timestamp: now),
                        now: now,
                        visual: nil,
                        summary: "Window geometry changed before bind, requesting fresh frame and AX"
                    )
                }
            }
            let windowDelta = CGVector(
                dx: newBounds.minX - boundScope.bounds.minX,
                dy: newBounds.minY - boundScope.bounds.minY
            )
            if let target = trackedTarget {
                let projected = target.currentFrame.offsetBy(dx: windowDelta.dx, dy: windowDelta.dy)
                lastTargetMovement = .windowShifted(windowDelta: windowDelta, newWindowBounds: newBounds, projectedTargetFrame: projected)
            }
            // WindowFrameStream alone owns captureGeneration and layoutRevision.
            // Never increment them here; invalidate, clear BOTH AX and frame identities, and await native rebind.
            retireBindingIfBound()
            clearEvidenceAndLuma()
            clearOwnActionSuppression()
            advanceMinimumEvidenceTimestamp(now)
            if isHeld {
                invalidatedDuringHold = .windowMoved
            }
            if invalidationReason == nil || invalidationReason == .captureHeld {
                invalidationReason = .windowMoved
            }
            invalidationsCount += 1
            axRechecksRequestedCount += 1
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.moved, timestamp: now, reason: .windowMoved),
                now: now,
                visual: nil,
                summary: "Bound window moved/resized; cleared AX+frame identities and awaiting native WindowFrameStream rebind"
            )

        case .sheetOrDialogAppeared(_, let title, let dialogBounds):
            guard matchesBoundWindow(event) else {
                return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Ignored dialog event on unrelated window")
            }
            guard WindowCaptureScope.allowsText(title) else {
                lastTargetMovement = .protectedContent
                return invalidate(reason: .secureControlDetected, now: now, summary: "Protected dialog appeared")
            }
            activeDialogBounds = dialogBounds
            lastTargetMovement = .occludedByDialog(bounds: dialogBounds)
            requireFreshAXReread(now: now)
            semanticEscalationsCount += 1
            return decision(
                .escalateSemantic(reason: "unexpected_dialog_appeared"),
                notice: makeNotice(.dialogAppeared, timestamp: now),
                now: now,
                visual: nil,
                summary: "Unexpected sheet/dialog appeared"
            )

        case .sheetOrDialogDismissed:
            guard matchesBoundWindow(event) else {
                return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Ignored dialog dismissal on unrelated window")
            }
            activeDialogBounds = nil
            requireFreshAXReread(now: now)
            axRechecksRequestedCount += 1
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.changed, timestamp: now),
                now: now,
                visual: nil,
                summary: "Sheet/dialog dismissed; recheck AX locally"
            )

        case .axFocusChanged, .axLayoutChanged, .axValueChanged:
            guard matchesBoundWindow(event) else {
                return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Ignored AX notice for unrelated window")
            }
            if let startedAt = ownActionStartedAt, now.isFinite, now >= startedAt,
               (now - startedAt) <= config.maxOwnActionSuppressionSeconds {
                deferredOwnActionNotice = true
                ownActionEventsDeferredCount += 1
                return decision(.ignoreLocal, notice: nil, now: now, visual: nil, summary: "Deferred AX notice during bounded own-action window")
            }
            requireFreshAXReread(now: now)
            axRechecksRequestedCount += 1
            return decision(
                .recheckAXLocal,
                notice: makeNotice(.changed, timestamp: now),
                now: now,
                visual: nil,
                summary: "AX notice received; recheck AX locally"
            )
        }
    }

    private mutating func requireFreshWindowEvidence(now: Double) {
        // An AX-only notice must not release the outstanding frame requirement.
        if let key = currentWindowKey { pendingWindowPairs.insert(key) }
        // A malformed or regressing delivery clock cannot erase the bind or the
        // latest accepted read.
        if let receivedAt = latestEvidenceReceivedAt {
            advanceMinimumEvidenceTimestamp(receivedAt)
        }
        clearEvidenceAndLuma()
        requireFreshAXReread(now: now)
    }

    private mutating func requireFreshAXReread(now: Double) {
        lastAXIdentity = nil
        requiresRereadAfterMissedEvents = true
        advanceMinimumEvidenceTimestamp(now)
    }

    private mutating func expireOwnActionIfTimedOut(now: Double) {
        guard let startedAt = ownActionStartedAt else { return }
        if !now.isFinite || now < startedAt || (now - startedAt) > config.maxOwnActionSuppressionSeconds {
            advanceMinimumEvidenceTimestamp(startedAt)
            clearOwnActionSuppression()
            clearEvidenceAndLuma()
            advanceMinimumEvidenceTimestamp(now)
            requiresRereadAfterMissedEvents = true
        }
    }

    private mutating func clearOwnActionSuppression() {
        ownActionStartedAt = nil
        deferredOwnActionNotice = false
    }

    private mutating func invalidate(
        reason: CaptureInvalidationReason,
        now: Double,
        revoke: Bool = false,
        summary: String
    ) -> LocalObservationDecision {
        retireBindingIfBound()
        clearEvidenceAndLuma()
        clearOwnActionSuppression()
        advanceMinimumEvidenceTimestamp(now)
        if isHeld {
            invalidatedDuringHold = reason
        }
        invalidationReason = reason
        if revoke {
            isRevoked = true
            isHeld = false
            boundScope = nil
            boundScopeID = nil
            boundAt = nil
            latestEvidenceReceivedAt = nil
            trackedTarget = nil
        }
        invalidationsCount += 1
        return decision(
            .invalidateAndBlock(reason),
            notice: makeNotice(.scopeLost, timestamp: now, reason: reason),
            now: now,
            visual: nil,
            summary: summary
        )
    }

    private mutating func recordHighWater(
        scopeID: UUID,
        windowID: UInt32,
        captureGeneration: UInt64,
        layoutRevision: UInt64
    ) {
        let key = ScopeWindowKey(scopeID: scopeID, windowID: windowID)
        let existing = retiredHighWater[key]
        retiredHighWater[key] = HighWaterTuple(
            maxGeneration: max(existing?.maxGeneration ?? 0, captureGeneration),
            maxLayoutRevision: max(existing?.maxLayoutRevision ?? 0, layoutRevision)
        )
    }

    private mutating func retireBindingIfBound() {
        guard let sid = boundScopeID, let scope = boundScope else { return }
        // Hold, geometry changes and invalidation can arrive on a regressed
        // clock. Preserve trusted times before revocation clears the binding.
        if let receivedAt = latestEvidenceReceivedAt { advanceMinimumEvidenceTimestamp(receivedAt) }
        if let startedAt = ownActionStartedAt { advanceMinimumEvidenceTimestamp(startedAt) }
        recordHighWater(
            scopeID: sid,
            windowID: scope.windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision
        )
    }

    private mutating func advanceMinimumEvidenceTimestamp(_ timestamp: Double) {
        guard timestamp.isFinite else { return }
        if let current = minimumEvidenceTimestamp {
            minimumEvidenceTimestamp = max(current, timestamp)
        } else {
            minimumEvidenceTimestamp = timestamp
        }
    }

    private mutating func clearEvidenceAndLuma() {
        lastFrameIdentity = nil
        lastAXIdentity = nil
        pendingVisualChange = nil
        if !baselineLuma.isEmpty {
            for i in baselineLuma.indices { baselineLuma[i] = 0 }
            baselineLuma.removeAll(keepingCapacity: false)
        }
        if var prev = previousLuma {
            for i in prev.indices { prev[i] = 0 }
            prev.removeAll(keepingCapacity: false)
            previousLuma = nil
        }
    }

    private func currentPairingStatus() -> EvidencePairingStatus {
        guard let frameID = lastFrameIdentity, let axID = lastAXIdentity else {
            return .unknown
        }
        return frameID.pairsWith(axID) ? .paired : .unknown
    }

    private func makeNotice(
        _ kind: SceneEventKind,
        frameSeq: UInt32? = nil,
        timestamp: Double,
        reason: CaptureInvalidationReason? = nil
    ) -> SceneEventNotice {
        SceneEventNotice(
            kind: kind,
            scopeID: boundScopeID,
            windowID: boundScope?.windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            frameSeq: frameSeq ?? lastFrameIdentity?.frameSeq,
            timestamp: timestamp,
            reason: reason
        )
    }

    private func matchesBoundWindow(_ event: ObservationWindowEvent) -> Bool {
        guard let boundScope else { return false }
        guard event.sourcePID == boundScope.pid else { return false }
        if let wid = event.sourceWindowID, wid != 0, wid != boundScope.windowID {
            return false
        }
        return true
    }

    private func crossModalSkew() -> Double? {
        guard let frameTS = lastFrameIdentity?.timestamp, let axTS = lastAXIdentity?.timestamp else { return nil }
        return abs(frameTS - axTS)
    }

    private func rect(from frame: [Double]) -> CGRect? {
        guard frame.count == 4, frame.allSatisfy(\.isFinite), frame[2] > 0, frame[3] > 0 else { return nil }
        return CGRect(x: frame[0], y: frame[1], width: frame[2], height: frame[3])
    }

    private func normalize(rect: CGRect, in windowBounds: CGRect) -> CGRect {
        guard windowBounds.width > 0, windowBounds.height > 0 else { return .zero }
        return CGRect(
            x: (rect.minX - windowBounds.minX) / windowBounds.width,
            y: (rect.minY - windowBounds.minY) / windowBounds.height,
            width: rect.width / windowBounds.width,
            height: rect.height / windowBounds.height
        )
    }

    private mutating func decision(
        _ route: LocalEscalationRoute,
        notice: SceneEventNotice?,
        now: Double,
        visual: VisualChangeReport?,
        summary: String
    ) -> LocalObservationDecision {
        let state = freshness(now: now)
        // Identity alone cannot complete recovery. Both reads must pass age,
        // skew and cutoff checks after visual and AX processing has finished.
        if state.freshForRereadOnly, state.pairing == .paired, let key = currentWindowKey {
            pendingWindowPairs.remove(key)
        }
        return LocalObservationDecision(
            route: route,
            sceneNotice: notice,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            freshness: state,
            visualChange: visual,
            targetMovement: lastTargetMovement,
            localSummary: summary
        )
    }
}
