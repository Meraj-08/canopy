import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("G2 · Isolated local movement decision logic (synthetic only)")
struct LocalMovementDecisionTests {
    private let scopeID = UUID()
    private let handleID = UUID()
    private let ownerID = "broker-session-1"
    private let retina = DisplayGeometry(id: 1, widthPt: 1512, heightPt: 982, scale: 2.0, originX: 0, originY: 0)
    private let external = DisplayGeometry(id: 2, widthPt: 1920, heightPt: 1080, scale: 1.0, originX: 1512, originY: 0)

    private var scope: WindowCaptureScope {
        WindowCaptureScope(
            pid: 601,
            bundle: "com.example.CanvasApp",
            windowID: 8801,
            bounds: CGRect(x: 100, y: 100, width: 800, height: 600),
            display: retina
        )
    }

    private var retinaDisplay: WindowDisplay {
        WindowDisplay(
            cocoaBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            visible: CGRect(x: 0, y: 0, width: 1512, height: 944),
            primaryTop: 982,
            id: 1,
            scale: 2.0,
            isPrimary: true,
            notchTopInset: 38
        )
    }

    private func fullPermission(
        appPermissionGranted: Bool = true,
        providerConsentGranted: Bool = true,
        captureAuthorized: Bool = true,
        authorityActive: Bool = true,
        stopRequested: Bool = false,
        hasUnresolvedWrite: Bool = false,
        userInterventionDetected: Bool = false,
        takeoverMonitorHealthy: Bool = true
    ) -> MovementPermissionState {
        MovementPermissionState(
            appPermissionGranted: appPermissionGranted,
            providerConsentGranted: providerConsentGranted,
            captureAuthorized: captureAuthorized,
            authorityActive: authorityActive,
            stopRequested: stopRequested,
            hasUnresolvedWrite: hasUnresolvedWrite,
            userInterventionDetected: userInterventionDetected,
            takeoverMonitorHealthy: takeoverMonitorHealthy
        )
    }

    private func validLease(
        ownerID: String? = nil,
        scopeID: UUID? = nil,
        windowID: UInt32 = 8801,
        captureGeneration: UInt64 = 4,
        layoutRevision: UInt64 = 1,
        issuedAt: Double = 99.0,
        expiresAt: Double = 105.0,
        isActive: Bool = true
    ) -> LiveOwnerLease {
        LiveOwnerLease(
            ownerID: ownerID ?? self.ownerID,
            scopeID: scopeID ?? self.scopeID,
            windowID: windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            issuedAt: issuedAt,
            expiresAt: expiresAt,
            isActive: isActive
        )
    }

    private func validRef(
        expectedHandle: UUID? = nil,
        matchedHandles: [UUID]? = nil,
        targetRef: Int = 5,
        scopeID: UUID? = nil,
        windowID: UInt32 = 8801,
        captureGeneration: UInt64 = 4,
        layoutRevision: UInt64 = 1,
        appPermission: Bool = true,
        providerConsent: Bool = true
    ) -> ObjectReferenceRevalidation {
        let h = expectedHandle ?? handleID
        return ObjectReferenceRevalidation(
            expectedHandle: h,
            matchedHandles: matchedHandles ?? [h],
            targetRef: targetRef,
            scopeID: scopeID ?? self.scopeID,
            windowID: windowID,
            captureGeneration: captureGeneration,
            layoutRevision: layoutRevision,
            appPermission: appPermission,
            providerConsent: providerConsent
        )
    }

    private func freshState(
        status: ObservationFreshnessState.Status = .fresh,
        pairing: EvidencePairingStatus = .paired,
        frameTimestamp: Double = 100.0,
        axTimestamp: Double = 100.05,
        freshForRereadOnly: Bool = true
    ) -> ObservationFreshnessState {
        let frameID = NativeObservationIdentity(
            scopeID: scopeID, windowID: 8801, captureGeneration: 4, layoutRevision: 1, frameSeq: 12, timestamp: frameTimestamp
        )
        let axID = NativeObservationIdentity(
            scopeID: scopeID, windowID: 8801, captureGeneration: 4, layoutRevision: 1, frameSeq: nil, timestamp: axTimestamp
        )
        return ObservationFreshnessState(
            status: status,
            pairing: pairing,
            invalidationReason: nil,
            scopeID: scopeID,
            windowID: 8801,
            captureGeneration: 4,
            layoutRevision: 1,
            frameIdentity: frameID,
            axIdentity: axID,
            frameAgeSeconds: 0.1,
            axAgeSeconds: 0.05,
            crossModalSkewSeconds: abs(frameTimestamp - axTimestamp),
            requiresNativePrecommitCheck: true,
            freshForRereadOnly: freshForRereadOnly
        )
    }

    private func baseInput(
        now: Double = 100.1,
        ownerLease: LiveOwnerLease? = nil,
        observedScope: WindowCaptureScope? = nil,
        observedDisplay: WindowDisplay? = nil,
        targetIsFrontmost: Bool = true,
        isUnobscured: Bool = true,
        axScanStatus: String = "complete",
        axElements: [AXElementSnapshot]? = nil,
        freshness: ObservationFreshnessState? = nil,
        permission: MovementPermissionState? = nil,
        referenceRevalidation: ObjectReferenceRevalidation? = nil,
        latestVisualChange: VisualChangeReport? = nil,
        latestSceneNotice: SceneEventNotice? = nil,
        latestTargetMovement: TargetMovementState = .stationary,
        proposedStep: ProposedMotionStep? = nil,
        lastWriteTimestamp: Double? = nil
    ) -> LocalMovementInput {
        let defaultElement = AXElementSnapshot(ref: 5, role: "AXButton", label: "Layer Mask", frame: [200, 200, 120, 40])
        let defaultStep = ProposedMotionStep(
            currentPoint: CGPoint(x: 240, y: 220),
            nextPoint: CGPoint(x: 264, y: 220),
            cumulativeTravelPt: 40,
            expectedTargetRef: 5,
            expectedTargetRole: "AXButton",
            expectedTargetLabel: "Layer Mask"
        )
        return LocalMovementInput(
            now: now,
            expectedOwnerID: ownerID,
            ownerLease: ownerLease ?? validLease(),
            expectedScopeID: scopeID,
            expectedScope: scope,
            observedScope: observedScope ?? scope,
            observedDisplay: observedDisplay ?? retinaDisplay,
            targetIsFrontmost: targetIsFrontmost,
            isUnobscured: isUnobscured,
            axScanStatus: axScanStatus,
            axElements: axElements ?? [defaultElement],
            freshness: freshness ?? freshState(),
            permission: permission ?? fullPermission(),
            referenceRevalidation: referenceRevalidation ?? validRef(),
            latestVisualChange: latestVisualChange,
            latestSceneNotice: latestSceneNotice,
            latestTargetMovement: latestTargetMovement,
            proposedStep: proposedStep ?? defaultStep,
            lastWriteTimestamp: lastWriteTimestamp
        )
    }

    @Test func allowsBoundedStepWhenIdentityPermissionLeaseUUIDAndBoundsAllMatch() throws {
        let decision = LocalMovementDecisionEngine.evaluate(baseInput())
        #expect(decision.action == .allowBoundedStep)
        #expect(decision.reason == .ready)
        #expect(!decision.retargetedFromPixelsOrEvents)
        #expect(decision.requiresNativePrecommitCheck)
        #expect(decision.scopeID == scopeID)
        #expect(decision.windowID == 8801)

        let encoded = try JSONEncoder().encode(decision)
        let decoded = try JSONDecoder().decode(LocalMovementDecision.self, from: encoded)
        #expect(decoded == decision)
    }

    @Test func totalTravelCanBeStricterThanTheStepLimit() throws {
        let policy = BoundedMotionPolicy(maxTotalMotionPt: 10)
        #expect(policy.maxStepDeltaPt == 48)
        #expect(policy.maxTotalMotionPt == 10)

        func motion(_ distance: Double, traveled: Double = 0) -> LocalMovementInput {
            baseInput(proposedStep: ProposedMotionStep(
                currentPoint: CGPoint(x: 240, y: 220), nextPoint: CGPoint(x: 240 + distance, y: 220),
                cumulativeTravelPt: traveled, expectedTargetRef: 5,
                expectedTargetRole: "AXButton", expectedTargetLabel: "Layer Mask"
            ))
        }

        #expect(LocalMovementDecisionEngine.evaluate(motion(24), policy: policy).action == .haltAndReleaseInput)
        let json = #"{"max_step_delta_pt":48,"max_total_motion_pt":10,"max_frame_age_seconds":1.5,"max_ax_age_seconds":1.5,"max_cross_modal_skew_seconds":0.75}"#
        let decoded = try JSONDecoder().decode(BoundedMotionPolicy.self, from: Data(json.utf8))
        #expect(decoded == policy)
        #expect(LocalMovementDecisionEngine.evaluate(motion(6, traveled: 4), policy: decoded).action == .allowBoundedStep)
        #expect(LocalMovementDecisionEngine.evaluate(motion(6, traveled: 5), policy: decoded).reason == .motionUnboundedOrOutOfBounds)
    }

    @Test func rejectsOverlappingDisplayWithDifferentIdentityOrScale() {
        for (id, scale) in [(2, 2.0), (1, 1.0)] {
            let display = WindowDisplay(
                cocoaBounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
                visible: CGRect(x: 0, y: 0, width: 1512, height: 944),
                primaryTop: 982, id: UInt32(id), scale: scale, isPrimary: true, notchTopInset: 38
            )
            let decision = LocalMovementDecisionEngine.evaluate(baseInput(observedDisplay: display))
            #expect(decision.action == .haltAndReleaseInput)
            #expect(decision.reason == .displayOrScaleChanged)
        }
    }

    @Test func neverAutoRetargetsFromPixelShiftsOrSceneEvents() {
        let visualShift = VisualChangeReport(
            kind: .targetVisualShift,
            changedCellCount: 6,
            persistentCellCount: 6,
            oscillatingCellCount: 0,
            meanNormalizedDiff: 0.04,
            maxCellDelta: 180,
            normalizedBounds: CGRect(x: 0.25, y: 0.25, width: 0.125, height: 0.125),
            windowPointBounds: CGRect(x: 300, y: 250, width: 100, height: 75),
            intersectsTrackedTarget: true,
            targetROIFractionChanged: 0.75,
            estimatedShiftGrid: CGVector(dx: 1, dy: 0),
            estimatedShiftPt: CGVector(dx: 50, dy: 0)
        )
        let fromVisual = LocalMovementDecisionEngine.evaluate(baseInput(latestVisualChange: visualShift))
        #expect(fromVisual.action == .pauseAndRevalidate)
        #expect(fromVisual.reason == .visualOrEventDriftRequiresRevalidation)
        #expect(!fromVisual.retargetedFromPixelsOrEvents)

        let movedNotice = SceneEventNotice(
            kind: .moved, scopeID: scopeID, windowID: 8801,
            captureGeneration: 4, layoutRevision: 1, frameSeq: 12, timestamp: 100.1
        )
        let fromEvent = LocalMovementDecisionEngine.evaluate(baseInput(latestSceneNotice: movedNotice))
        #expect(fromEvent.action == .pauseAndRevalidate)
        #expect(fromEvent.reason == .visualOrEventDriftRequiresRevalidation)
        #expect(!fromEvent.retargetedFromPixelsOrEvents)

        let movedTarget = LocalMovementDecisionEngine.evaluate(
            baseInput(latestTargetMovement: .movedWithinWindow(delta: CGVector(dx: 12, dy: 0), observedFrame: CGRect(x: 212, y: 200, width: 120, height: 40), source: .ax))
        )
        #expect(movedTarget.action == .pauseAndRevalidate)
        #expect(!movedTarget.retargetedFromPixelsOrEvents)

        let spinner = VisualChangeReport(
            kind: .transientAnimation, changedCellCount: 2, persistentCellCount: 0, oscillatingCellCount: 2,
            meanNormalizedDiff: 0.01, maxCellDelta: 80, normalizedBounds: nil, windowPointBounds: nil,
            intersectsTrackedTarget: false, targetROIFractionChanged: 0, estimatedShiftGrid: nil, estimatedShiftPt: nil
        )
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(latestVisualChange: spinner)).action == .allowBoundedStep)
    }

    @Test func rejectsUnboundUUIDExpiredOrWrongOwnerLeaseAndMismatchedScopeGenRev() {
        // UUID bound to another control ref (ref 9 != expectedTargetRef 5).
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(referenceRevalidation: validRef(targetRef: 9))).reason == .referenceHandleInvalid)

        // UUID bound to wrong scopeID / windowID / generation / layoutRevision.
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(referenceRevalidation: validRef(scopeID: UUID()))).reason == .referenceHandleInvalid)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(referenceRevalidation: validRef(windowID: 9999))).reason == .referenceHandleInvalid)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(referenceRevalidation: validRef(captureGeneration: 3))).reason == .referenceHandleInvalid)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(referenceRevalidation: validRef(layoutRevision: 0))).reason == .referenceHandleInvalid)

        // Duplicate/ambiguous UUID match.
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(referenceRevalidation: validRef(matchedHandles: [handleID, UUID()]))).reason == .referenceHandleInvalid)

        // Revoked provider consent on UUID.
        let revokedRef = LocalMovementDecisionEngine.evaluate(baseInput(referenceRevalidation: validRef(providerConsent: false)))
        #expect(revokedRef.action == .haltAndReleaseInput)
        #expect(revokedRef.reason == .permissionDenied)

        // Expired lease, wrong-owner lease, inactive lease, and mismatched lease scope/gen/rev all halt.
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(now: 105.0, ownerLease: validLease(expiresAt: 105.0))).reason == .liveOwnerInvalid)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(ownerLease: validLease(ownerID: "other-broker"))).reason == .liveOwnerInvalid)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(ownerLease: validLease(isActive: false))).reason == .liveOwnerInvalid)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(ownerLease: validLease(scopeID: UUID()))).reason == .liveOwnerInvalid)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(ownerLease: validLease(captureGeneration: 3))).reason == .liveOwnerInvalid)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(ownerLease: validLease(layoutRevision: 0))).reason == .liveOwnerInvalid)

        // Missing actual AX target (empty elements) pauses even when UUID and lease are valid.
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(axElements: [])).reason == .targetAmbiguousOrMissing)
    }

    @Test func pausesOnAmbiguityFocusLossStaleFramesOwnActionAndMissedEvents() {
        let lookAlikeElements = [
            AXElementSnapshot(ref: 5, role: "AXButton", label: "Layer Mask", frame: [200, 200, 120, 40]),
            AXElementSnapshot(ref: 6, role: "AXButton", label: "Lаyer Mask", frame: [340, 200, 120, 40])
        ]
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(axElements: lookAlikeElements)).reason == .targetAmbiguousOrMissing)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(targetIsFrontmost: false)).reason == .focusChanged)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(freshness: freshState(status: .staleFrame, freshForRereadOnly: false))).reason == .staleOrUnpairedEvidence)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(freshness: freshState(status: .unknownOwnActionInFlight, pairing: .unknown, freshForRereadOnly: false))).reason == .staleOrUnpairedEvidence)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(freshness: freshState(pairing: .unknown))).reason == .staleOrUnpairedEvidence)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(lastWriteTimestamp: 100.02)).reason == .preWriteEvidence)

        // Blocker 6: freshness computed earlier must NOT outlive its age limit at decision time `now`,
        // and future timestamps or excessive cross-modal skew must also pause and revalidate.
        let staleAtDecision = LocalMovementDecisionEngine.evaluate(baseInput(now: 104.9))
        #expect(staleAtDecision.action == .pauseAndRevalidate)
        #expect(staleAtDecision.reason == .staleOrUnpairedEvidence)

        let futureFrame = LocalMovementDecisionEngine.evaluate(baseInput(now: 100.1, freshness: freshState(frameTimestamp: 100.5, axTimestamp: 100.05)))
        #expect(futureFrame.action == .pauseAndRevalidate)
        #expect(futureFrame.reason == .staleOrUnpairedEvidence)

        let futureAX = LocalMovementDecisionEngine.evaluate(baseInput(now: 100.1, freshness: freshState(frameTimestamp: 100.0, axTimestamp: 100.5)))
        #expect(futureAX.action == .pauseAndRevalidate)
        #expect(futureAX.reason == .staleOrUnpairedEvidence)

        let skewed = LocalMovementDecisionEngine.evaluate(baseInput(now: 101.0, freshness: freshState(frameTimestamp: 99.8, axTimestamp: 100.9)))
        #expect(skewed.action == .pauseAndRevalidate)
        #expect(skewed.reason == .staleOrUnpairedEvidence)

        // Exact age limit boundary (1.5s allowed, > 1.5s paused).
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(now: 101.5, freshness: freshState(frameTimestamp: 100.0, axTimestamp: 100.05))).action == .allowBoundedStep)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(now: 101.501, freshness: freshState(frameTimestamp: 100.0, axTimestamp: 100.05))).reason == .staleOrUnpairedEvidence)

        // Exact cross-modal skew boundary (0.75s allowed, > 0.75s paused).
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(now: 100.8, freshness: freshState(frameTimestamp: 100.0, axTimestamp: 100.75))).action == .allowBoundedStep)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(now: 100.8, freshness: freshState(frameTimestamp: 100.0, axTimestamp: 100.751))).reason == .staleOrUnpairedEvidence)

        // Missing both, missing frame only, or missing AX only always pauses (no pairing bypass switch).
        func bare(_ hasFrame: Bool, _ hasAX: Bool) -> ObservationFreshnessState {
            let fid = NativeObservationIdentity(scopeID: scopeID, windowID: 8801, captureGeneration: 4, layoutRevision: 1, frameSeq: 12, timestamp: 100.0)
            let aid = NativeObservationIdentity(scopeID: scopeID, windowID: 8801, captureGeneration: 4, layoutRevision: 1, frameSeq: nil, timestamp: 100.0)
            return ObservationFreshnessState(
                status: .fresh, pairing: .paired, invalidationReason: nil,
                scopeID: scopeID, windowID: 8801, captureGeneration: 4, layoutRevision: 1,
                frameIdentity: hasFrame ? fid : nil, axIdentity: hasAX ? aid : nil,
                frameAgeSeconds: 0, axAgeSeconds: 0, crossModalSkewSeconds: 0,
                requiresNativePrecommitCheck: true, freshForRereadOnly: true
            )
        }
        for pair in [(false, false), (true, false), (false, true)] {
            let missing = LocalMovementDecisionEngine.evaluate(baseInput(now: 100.1, freshness: bare(pair.0, pair.1)))
            #expect(missing.action == .pauseAndRevalidate)
            #expect(missing.reason == .staleOrUnpairedEvidence)
        }

        // Excessive, negative, or non-finite overrides across ALL FIVE limits cannot widen safe caps.
        let excessivePolicy = BoundedMotionPolicy(
            maxStepDeltaPt: 999,
            maxTotalMotionPt: 9999,
            maxFrameAgeSeconds: 99,
            maxAXAgeSeconds: 99,
            maxCrossModalSkewSeconds: 99
        )
        #expect(excessivePolicy.maxStepDeltaPt == 48.0)
        #expect(excessivePolicy.maxTotalMotionPt == 600.0)
        #expect(excessivePolicy.maxFrameAgeSeconds == 1.5)
        #expect(excessivePolicy.maxAXAgeSeconds == 1.5)
        #expect(excessivePolicy.maxCrossModalSkewSeconds == 0.75)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(now: 102.0, freshness: freshState(frameTimestamp: 100.0, axTimestamp: 100.5)), policy: excessivePolicy).reason == .staleOrUnpairedEvidence)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(now: 101.0, freshness: freshState(frameTimestamp: 100.0, axTimestamp: 100.76)), policy: excessivePolicy).reason == .staleOrUnpairedEvidence)

        // Step > 48pt and total travel > 600pt still halt even with excessivePolicy.
        let overStep = ProposedMotionStep(
            currentPoint: CGPoint(x: 200, y: 200), nextPoint: CGPoint(x: 260, y: 200),
            cumulativeTravelPt: 0, expectedTargetRef: 5, expectedTargetRole: "AXButton", expectedTargetLabel: "Layer Mask"
        )
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(proposedStep: overStep), policy: excessivePolicy).reason == .motionUnboundedOrOutOfBounds)
        let overTotal = ProposedMotionStep(
            currentPoint: CGPoint(x: 200, y: 200), nextPoint: CGPoint(x: 224, y: 200),
            cumulativeTravelPt: 590, expectedTargetRef: 5, expectedTargetRole: "AXButton", expectedTargetLabel: "Layer Mask"
        )
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(proposedStep: overTotal), policy: excessivePolicy).reason == .motionUnboundedOrOutOfBounds)

        // Stricter policy is preserved.
        let strictPolicy = BoundedMotionPolicy(maxStepDeltaPt: 16, maxTotalMotionPt: 120, maxFrameAgeSeconds: 0.5, maxAXAgeSeconds: 0.5, maxCrossModalSkewSeconds: 0.25)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(now: 100.6, freshness: freshState(frameTimestamp: 100.0, axTimestamp: 100.2)), policy: strictPolicy).reason == .staleOrUnpairedEvidence)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(proposedStep: ProposedMotionStep(currentPoint: CGPoint(x: 200, y: 200), nextPoint: CGPoint(x: 220, y: 200), expectedTargetRef: 5, expectedTargetRole: "AXButton", expectedTargetLabel: "Layer Mask")), policy: strictPolicy).reason == .motionUnboundedOrOutOfBounds)

        // Non-finite or negative values clamp to minimums in init and FAIL JSON decoding.
        let badInitPolicy = BoundedMotionPolicy(
            maxStepDeltaPt: .infinity,
            maxTotalMotionPt: .nan,
            maxFrameAgeSeconds: .nan,
            maxAXAgeSeconds: -1.0,
            maxCrossModalSkewSeconds: .infinity
        )
        #expect(badInitPolicy.maxStepDeltaPt == BoundedMotionPolicy.minAllowedStepDeltaPt)
        #expect(badInitPolicy.maxTotalMotionPt == BoundedMotionPolicy.minAllowedTotalMotionPt)
        #expect(badInitPolicy.maxFrameAgeSeconds == BoundedMotionPolicy.minAllowedSeconds)
        #expect(badInitPolicy.maxAXAgeSeconds == BoundedMotionPolicy.minAllowedSeconds)
        #expect(badInitPolicy.maxCrossModalSkewSeconds == BoundedMotionPolicy.minAllowedSeconds)

        for badJSON in [
            #"{"max_step_delta_pt":99,"max_total_motion_pt":600,"max_frame_age_seconds":1.5,"max_ax_age_seconds":1.5,"max_cross_modal_skew_seconds":0.75}"#,
            #"{"max_step_delta_pt":48,"max_total_motion_pt":0,"max_frame_age_seconds":1.5,"max_ax_age_seconds":1.5,"max_cross_modal_skew_seconds":0.75}"#,
            #"{"max_step_delta_pt":48,"max_total_motion_pt":999,"max_frame_age_seconds":1.5,"max_ax_age_seconds":1.5,"max_cross_modal_skew_seconds":0.75}"#,
            #"{"max_step_delta_pt":48,"max_total_motion_pt":600,"max_frame_age_seconds":-2,"max_ax_age_seconds":1.5,"max_cross_modal_skew_seconds":0.75}"#,
            #"{"max_step_delta_pt":48,"max_total_motion_pt":600,"max_frame_age_seconds":60,"max_ax_age_seconds":60,"max_cross_modal_skew_seconds":60}"#
        ] {
            #expect((try? JSONDecoder().decode(BoundedMotionPolicy.self, from: Data(badJSON.utf8))) == nil)
        }
        // Valid JSON decodes cleanly.
        let validDecoded = try? JSONDecoder().decode(
            BoundedMotionPolicy.self,
            from: Data(#"{"max_step_delta_pt":32,"max_total_motion_pt":300,"max_frame_age_seconds":1.0,"max_ax_age_seconds":1.0,"max_cross_modal_skew_seconds":0.5}"#.utf8)
        )
        #expect(validDecoded == BoundedMotionPolicy(maxStepDeltaPt: 32, maxTotalMotionPt: 300, maxFrameAgeSeconds: 1.0, maxAXAgeSeconds: 1.0, maxCrossModalSkewSeconds: 0.5))

        let missedNotice = SceneEventNotice(
            kind: .unknownReread, scopeID: scopeID, windowID: 8801,
            captureGeneration: 4, layoutRevision: 1, timestamp: 100.2
        )
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(latestSceneNotice: missedNotice)).reason == .missedOrCoalescedEvents)
    }

    @Test func haltsOnStopUserInterventionExcludedBundleScaleChangeAndUnboundedMotion() {
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(permission: fullPermission(stopRequested: true))).reason == .stopRequested)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(permission: fullPermission(userInterventionDetected: true))).reason == .userIntervention)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(permission: fullPermission(hasUnresolvedWrite: true))).reason == .unresolvedWrite)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(permission: fullPermission(takeoverMonitorHealthy: false))).reason == .takeoverMonitorUnhealthy)

        let excludedScope = WindowCaptureScope(pid: 901, bundle: "com.1password.1password", windowID: 8801, bounds: scope.bounds, display: retina)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(observedScope: excludedScope)).reason == .excludedBundle)

        let movedDisplayScope = WindowCaptureScope(pid: 601, bundle: scope.bundle, windowID: 8801, bounds: scope.bounds, display: external)
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(observedScope: movedDisplayScope)).reason == .displayOrScaleChanged)

        let bigStep = ProposedMotionStep(
            currentPoint: CGPoint(x: 200, y: 200), nextPoint: CGPoint(x: 320, y: 200),
            cumulativeTravelPt: 0, expectedTargetRef: 5, expectedTargetRole: "AXButton", expectedTargetLabel: "Layer Mask"
        )
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(proposedStep: bigStep)).reason == .motionUnboundedOrOutOfBounds)

        let outsideStep = ProposedMotionStep(
            currentPoint: CGPoint(x: 890, y: 200), nextPoint: CGPoint(x: 920, y: 200),
            cumulativeTravelPt: 0, expectedTargetRef: 5, expectedTargetRole: "AXButton", expectedTargetLabel: "Layer Mask"
        )
        #expect(LocalMovementDecisionEngine.evaluate(baseInput(proposedStep: outsideStep)).reason == .motionUnboundedOrOutOfBounds)
    }

    @Test func measuresSyntheticMovementDecisionLatencySeparatelyFromDeviceClaims() throws {
        let input = baseInput()
        let report = SyntheticLatencyReport.measure(operation: "g2_local_movement_decision", iterations: 200) {
            let result = LocalMovementDecisionEngine.evaluate(input)
            #expect(result.action == .allowBoundedStep)
        }
        #expect(report.provenance == .syntheticOfflineNotDeviceClaim)
        let p50 = try #require(report.p50Ms)
        let p95 = try #require(report.p95Ms)
        #expect(p95 < 10.0)
        print("Synthetic offline only (not device claim) · \(report.operation) n=\(report.iterations): p50=\(p50)ms p95=\(p95)ms p99=\(report.p99Ms ?? -1)ms max=\(report.maxMs ?? -1)ms")
    }
}
