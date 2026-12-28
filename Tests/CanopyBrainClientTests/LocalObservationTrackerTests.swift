import CoreGraphics
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Section 2 · Local observation change tracking, freshness, movement, invalidation, and synthetic latency")
struct LocalObservationTrackerTests {
    private let retina = DisplayGeometry(id: 1, widthPt: 1512, heightPt: 982, scale: 2.0, originX: 0, originY: 0)
    private let external = DisplayGeometry(id: 2, widthPt: 1920, heightPt: 1080, scale: 1.0, originX: 1512, originY: 0)
    private let scopeID = UUID()

    private var editorScope: WindowCaptureScope {
        WindowCaptureScope(
            pid: 501,
            bundle: "com.example.Editor",
            windowID: 7701,
            bounds: CGRect(x: 100, y: 80, width: 800, height: 640),
            display: retina
        )
    }

    private func flatGrid(_ luma: UInt8, width: Int = 16, height: Int = 16) -> [UInt8] {
        Array(repeating: luma, count: width * height)
    }

    private func paintRect(
        in grid: inout [UInt8],
        cols: ClosedRange<Int>,
        rows: ClosedRange<Int>,
        luma: UInt8,
        width: Int = 16
    ) {
        for r in rows {
            for c in cols {
                grid[r * width + c] = luma
            }
        }
    }

    private func makeFrame(
        scopeID: UUID? = nil,
        seq: UInt32,
        generation: UInt64,
        layoutRevision: UInt64,
        timestamp: Double,
        scope: WindowCaptureScope? = nil,
        luma: [UInt8]
    ) -> LocalFrameSample {
        LocalFrameSample(
            scopeID: scopeID ?? self.scopeID,
            sequence: seq,
            captureGeneration: generation,
            layoutRevision: layoutRevision,
            timestamp: timestamp,
            scope: scope ?? editorScope,
            gridWidth: 16,
            gridHeight: 16,
            luma: luma
        )
    }

    @Test func equalTimeReplayCannotReplaceEvidenceOrDismissPendingChange() {
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
        let base = flatGrid(30)
        var changed = base
        paintRect(in: &changed, cols: 2...5, rows: 3...6, luma: 220)
        func sample(_ sequence: UInt32, _ pixels: [UInt8]) -> LocalFrameSample {
            makeFrame(seq: sequence, generation: 5, layoutRevision: 2, timestamp: 10.1, luma: pixels)
        }
        tracker.ingestFrame(sample(3, base), now: 10.1)
        tracker.ingestAXSnapshot(.init(scopeID: scopeID, captureGeneration: 5, layoutRevision: 2,
                                       timestamp: 10.1, scope: editorScope, elements: []), now: 10.1)
        let before = tracker.freshness(now: 10.12)
        #expect(before.freshForRereadOnly)
        for seq: UInt32 in [2, 3] {
            var copy = tracker
            let replay = copy.ingestFrame(sample(seq, changed), now: 10.12)
            #expect(replay.freshness == before)
            #expect(replay.visualChange == nil)
            #expect(copy.metrics.staleFramesDropped == 1)
        }
        tracker.ingestFrame(sample(5, changed), now: 10.13)
        #expect(tracker.lastFrameIdentity?.frameSeq == 5)
        #expect(!tracker.freshness(now: 10.13).freshForRereadOnly)
        tracker.ingestFrame(sample(4, base), now: 10.14)
        #expect(tracker.lastFrameIdentity?.frameSeq == 5)
        #expect(!tracker.freshness(now: 10.14).freshForRereadOnly)
        #expect(tracker.checkPendingVisualChange(now: 10.6) != nil)
    }

    @Test func equalTimeSequenceWrapAndNewGeneration() {
        var tracker = LocalObservationTracker()
        func bind(_ generation: UInt64) {
            tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: generation, layoutRevision: 2, now: 10)
        }
        func read(_ seq: UInt32, _ generation: UInt64, _ time: Double) {
            tracker.ingestFrame(makeFrame(seq: seq, generation: generation, layoutRevision: 2,
                                          timestamp: time, luma: flatGrid(30)), now: 10.2)
        }
        bind(5)
        read(.max, 5, 10.1)
        read(1, 5, 10.1)
        #expect(tracker.lastFrameIdentity?.frameSeq == 1)
        read(.max, 5, 10.1)
        #expect(tracker.lastFrameIdentity?.frameSeq == 1)
        read(3, 5, 10.09)
        #expect(tracker.lastFrameIdentity?.frameSeq == 1)
        read(40, 5, 10.2)
        #expect(tracker.lastFrameIdentity?.frameSeq == 40)
        bind(6)
        read(1, 6, 10.2)
        read(41, 5, 10.2)
        #expect(tracker.lastFrameIdentity?.captureGeneration == 6)
        #expect(tracker.lastFrameIdentity?.frameSeq == 1)
    }

    @Test func deduplicatesStaticFramesAndIgnoresTransientSpinner() {
        var tracker = LocalObservationTracker()
        let bound = tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 1, layoutRevision: 0, now: 10.0)
        #expect(bound.route == .observeUpdated)

        let base = flatGrid(40)
        let first = tracker.ingestFrame(makeFrame(seq: 1, generation: 1, layoutRevision: 0, timestamp: 10.0, luma: base), now: 10.0)
        #expect(first.route == .observeUpdated)
        #expect(!first.route.authorizesWrite)

        let dup = tracker.ingestFrame(makeFrame(seq: 2, generation: 1, layoutRevision: 0, timestamp: 10.2, luma: base), now: 10.2)
        #expect(dup.route == .ignoreLocal)
        #expect(dup.visualChange?.kind == .unchanged)
        #expect(dup.sceneNotice == nil)

        var spin1 = base
        paintRect(in: &spin1, cols: 1...2, rows: 1...2, luma: 140)
        var spin2 = base
        paintRect(in: &spin2, cols: 1...2, rows: 1...2, luma: 210)

        let s1 = tracker.ingestFrame(makeFrame(seq: 3, generation: 1, layoutRevision: 0, timestamp: 10.3, luma: spin1), now: 10.3)
        let s2 = tracker.ingestFrame(makeFrame(seq: 4, generation: 1, layoutRevision: 0, timestamp: 10.4, luma: spin2), now: 10.4)
        #expect(s1.route == .ignoreLocal)
        #expect(s1.visualChange?.kind == .transientAnimation)
        #expect(s2.route == .ignoreLocal)
        #expect(s2.visualChange?.kind == .transientAnimation)
        #expect(tracker.metrics.framesDeduplicated == 1)
        #expect(tracker.metrics.transientAnimationsIgnored == 2)
    }

    @Test func visualTargetShiftAndDialogEmitIDOnlyInvalidationHintsNeverRetargetingWrites() throws {
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 2, layoutRevision: 1, now: 1.0)

        let button = AXElementSnapshot(ref: 12, role: "AXButton", label: "Layer 1", frame: [300, 240, 100, 80])
        #expect(tracker.trackTarget(id: "layer-1", element: button, timestamp: 1.0) == .stationary)

        var base = flatGrid(30)
        paintRect(in: &base, cols: 4...5, rows: 4...5, luma: 220)
        _ = tracker.ingestFrame(makeFrame(seq: 1, generation: 2, layoutRevision: 1, timestamp: 1.0, luma: base), now: 1.0)

        var shifted = flatGrid(30)
        paintRect(in: &shifted, cols: 5...6, rows: 4...5, luma: 220)
        #expect(tracker.ingestFrame(makeFrame(seq: 2, generation: 2, layoutRevision: 1, timestamp: 1.1, luma: shifted), now: 1.1).route == .ignoreLocal)

        let confirmed = tracker.ingestFrame(makeFrame(seq: 3, generation: 2, layoutRevision: 1, timestamp: 1.2, luma: shifted), now: 1.2)
        #expect(confirmed.route == .recheckAXLocal)
        #expect(!confirmed.route.authorizesWrite)
        #expect(confirmed.visualChange?.kind == .targetVisualShift)
        #expect(confirmed.visualChange?.estimatedShiftGrid == CGVector(dx: 1, dy: 0))
        #expect(confirmed.sceneNotice?.kind == .moved)
        #expect(tracker.trackedTarget?.currentFrame == CGRect(x: 300, y: 240, width: 100, height: 80))

        var withDialog = shifted
        paintRect(in: &withDialog, cols: 10...13, rows: 10...13, luma: 240)
        _ = tracker.ingestFrame(makeFrame(seq: 4, generation: 2, layoutRevision: 1, timestamp: 1.3, luma: withDialog), now: 1.3)
        let escalated = tracker.ingestFrame(makeFrame(seq: 5, generation: 2, layoutRevision: 1, timestamp: 1.4, luma: withDialog), now: 1.4)
        #expect(escalated.route == .escalateSemantic(reason: "unexpected_visual_region"))
        #expect(escalated.sceneNotice?.kind == .dialogAppeared)

        let notice = try #require(escalated.sceneNotice)
        let encoded = try JSONEncoder().encode(notice)
        let decoded = try JSONDecoder().decode(SceneEventNotice.self, from: encoded)
        #expect(decoded == notice)
    }

    @Test func o1RegressionsRepeatedMovesNeverBumpGenerationAndAcceptRealReboundFrame() {
        // O1 repro: 3 repeated window moves from 5/2 must NOT bump tracker generation/layoutRevision
        // so that a real WindowFrameStream recovery/rebind at 6/3 succeeds cleanly.
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10.0)
        let btn = AXElementSnapshot(ref: 1, role: "AXButton", label: "Save", frame: [120, 120, 80, 30])
        _ = tracker.trackTarget(id: "save", element: btn, timestamp: 10.0)
        _ = tracker.ingestFrame(makeFrame(seq: 1, generation: 5, layoutRevision: 2, timestamp: 10.0, luma: flatGrid(50)), now: 10.0)
        _ = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(scopeID: scopeID, captureGeneration: 5, layoutRevision: 2, timestamp: 10.05, scope: editorScope, elements: [btn]),
            now: 10.05
        )
        #expect(tracker.freshness(now: 10.1).freshForRereadOnly)

        for step in 1...3 {
            let movedBounds = editorScope.bounds.offsetBy(dx: CGFloat(step * 10), dy: 0)
            let moved = tracker.ingestWindowEvent(
                ObservationWindowEvent(kind: .windowMoved(bounds: movedBounds, display: retina), timestamp: 10.1 + Double(step) * 0.05, sourcePID: 501, sourceWindowID: 7701),
                now: 10.1 + Double(step) * 0.05
            )
            #expect(moved.route == .recheckAXLocal)
            #expect(tracker.captureGeneration == 5)
            #expect(tracker.layoutRevision == 2)
            #expect(tracker.lastFrameIdentity == nil)
            #expect(tracker.lastAXIdentity == nil)
            #expect(!tracker.freshness(now: 10.3).freshForRereadOnly)
        }

        // Pre-move AX snapshot at 5/2 is rejected before mutating target while invalidated!
        let movedBtnAttempt = AXElementSnapshot(ref: 1, role: "AXButton", label: "Save", frame: [250, 250, 80, 30])
        let preMoveAX = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(scopeID: scopeID, captureGeneration: 5, layoutRevision: 2, timestamp: 10.35, scope: editorScope, elements: [movedBtnAttempt]),
            now: 10.35
        )
        #expect(preMoveAX.route == .invalidateAndBlock(.windowMoved))
        #expect(tracker.trackedTarget?.currentFrame == CGRect(x: 120, y: 120, width: 80, height: 30))
        #expect(tracker.lastAXIdentity == nil)

        // Real WindowFrameStream recovery rebinds to 6/3 with new bounds -> frame at 6/3 succeeds!
        let recoveredScope = WindowCaptureScope(
            pid: 501, bundle: editorScope.bundle, windowID: 7701,
            bounds: editorScope.bounds.offsetBy(dx: 30, dy: 0), display: retina
        )
        tracker.bind(scopeID: scopeID, scope: recoveredScope, captureGeneration: 6, layoutRevision: 3, now: 10.4)
        let realFrame = tracker.ingestFrame(
            makeFrame(seq: 2, generation: 6, layoutRevision: 3, timestamp: 10.45, scope: recoveredScope, luma: flatGrid(60)),
            now: 10.45
        )
        #expect(realFrame.route == .observeUpdated)
        #expect(tracker.captureGeneration == 6)
        #expect(tracker.layoutRevision == 3)
        #expect(tracker.freshness(now: 10.5).freshForRereadOnly)
    }

    @Test func o1RegressionsRejectsOld31On52OneSidedAndPreResumeAXBeforeTargetMutation() {
        // Old 3/1 AX on 5/2 bound tracker is rejected even one-sided (no frame ingested yet) and never mutates target.
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 50.0)
        let originalBtn = AXElementSnapshot(ref: 1, role: "AXButton", label: "Save", frame: [120, 120, 80, 30])
        _ = tracker.trackTarget(id: "save", element: originalBtn, timestamp: 50.0)

        let staleMovedBtn = AXElementSnapshot(ref: 1, role: "AXButton", label: "Save", frame: [300, 300, 80, 30])
        let old31 = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(scopeID: scopeID, captureGeneration: 3, layoutRevision: 1, timestamp: 50.05, scope: editorScope, elements: [staleMovedBtn]),
            now: 50.05
        )
        #expect(old31.route == .invalidateAndBlock(.staleGeneration))
        #expect(tracker.lastAXIdentity == nil)
        #expect(tracker.trackedTarget?.currentFrame == CGRect(x: 120, y: 120, width: 80, height: 30))
        #expect(tracker.metrics.staleAXDropped == 1)

        // Hold -> captureResumed(captureGeneration: 6) clears both identities and rejects pre-resume AX!
        _ = tracker.ingestWindowEvent(ObservationWindowEvent(kind: .captureHeld(reason: .captureHeld), timestamp: 50.1, sourcePID: 501, sourceWindowID: 7701), now: 50.1)
        let resumed = tracker.ingestWindowEvent(ObservationWindowEvent(kind: .captureResumed(captureGeneration: 6), timestamp: 50.2, sourcePID: 501, sourceWindowID: 7701), now: 50.2)
        #expect(resumed.route == .recheckAXLocal)
        #expect(tracker.captureGeneration == 6)

        // Pre-resume AX (old generation 5 OR timestamp <= resume time 50.2) rejected before target mutation.
        let preResumeOldGen = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(scopeID: scopeID, captureGeneration: 5, layoutRevision: 2, timestamp: 50.25, scope: editorScope, elements: [staleMovedBtn]),
            now: 50.25
        )
        #expect(preResumeOldGen.route == .invalidateAndBlock(.staleGeneration))
        let preResumeOldTS = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(scopeID: scopeID, captureGeneration: 6, layoutRevision: 2, timestamp: 50.15, scope: editorScope, elements: [staleMovedBtn]),
            now: 50.25
        )
        #expect(preResumeOldTS.route == .invalidateAndBlock(.staleGeneration))
        #expect(tracker.trackedTarget?.currentFrame == CGRect(x: 120, y: 120, width: 80, height: 30))
        #expect(tracker.lastAXIdentity == nil)

        // Fresh post-resume AX + frame at 6/2 succeed and pair.
        let postResumeAX = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(scopeID: scopeID, captureGeneration: 6, layoutRevision: 2, timestamp: 50.3, scope: editorScope, elements: [originalBtn]),
            now: 50.3
        )
        #expect(postResumeAX.route == .observeUpdated)
        _ = tracker.ingestFrame(makeFrame(seq: 10, generation: 6, layoutRevision: 2, timestamp: 50.32, luma: flatGrid(70)), now: 50.32)
        let paired = tracker.freshness(now: 50.4)
        #expect(paired.status == .fresh)
        #expect(paired.pairing == .paired)
        #expect(paired.freshForRereadOnly)
        #expect(tracker.freshness(now: 50.4, afterWriteTimestamp: 50.31).status == .preWriteEvidence)
    }

    @Test func o1RegressionsBlocksFramesAfterSecureControlAndRefusesResumeOnNonHold() {
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 4, layoutRevision: 1, now: 1.0)
        _ = tracker.ingestFrame(makeFrame(seq: 1, generation: 4, layoutRevision: 1, timestamp: 1.0, luma: flatGrid(100)), now: 1.0)
        #expect(tracker.hasRetainedLumaBytes)

        // Secure control invalidates and wipes BOTH identities and luma.
        let secureField = AXElementSnapshot(ref: 2, role: "AXSecureTextField", label: "Password", frame: [120, 120, 200, 24], secure: true)
        let blockedSecure = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(scopeID: scopeID, captureGeneration: 4, layoutRevision: 1, timestamp: 1.1, scope: editorScope, elements: [secureField]),
            now: 1.1
        )
        #expect(blockedSecure.route == .invalidateAndBlock(.secureControlDetected))
        #expect(!tracker.hasRetainedLumaBytes)
        #expect(tracker.lastFrameIdentity == nil)
        #expect(tracker.lastAXIdentity == nil)

        // Subsequent frame at matching 4/1 MUST remain blocked while invalidated!
        let frameAfterSecure = tracker.ingestFrame(
            makeFrame(seq: 2, generation: 4, layoutRevision: 1, timestamp: 1.2, luma: flatGrid(110)),
            now: 1.2
        )
        #expect(frameAfterSecure.route == .invalidateAndBlock(.secureControlDetected))
        #expect(tracker.lastFrameIdentity == nil)

        // captureResumed CANNOT lift secureControlDetected (hold only!).
        let resumeDenied = tracker.ingestWindowEvent(
            ObservationWindowEvent(kind: .captureResumed(captureGeneration: 5), timestamp: 1.3, sourcePID: 501, sourceWindowID: 7701),
            now: 1.3
        )
        #expect(resumeDenied.route == .invalidateAndBlock(.secureControlDetected))
        #expect(tracker.captureGeneration == 4)

        // Excluded password manager bundle is also rejected at bind.
        var excludedTracker = LocalObservationTracker()
        let onePasswordScope = WindowCaptureScope(
            pid: 901, bundle: "com.1password.1password", windowID: 9991,
            bounds: CGRect(x: 0, y: 0, width: 600, height: 400), display: retina
        )
        #expect(excludedTracker.bind(scopeID: scopeID, scope: onePasswordScope, captureGeneration: 1, layoutRevision: 0, now: 1.0).route == .invalidateAndBlock(.scopeRevoked))
    }

    @Test func o1RegressionsBoundsOwnActionSuppressionMarksUnknownMeanwhileAndClearsOnStop() {
        var tracker = LocalObservationTracker(config: LocalObservationConfig(maxOwnActionSuppressionSeconds: 0.5))
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 3, layoutRevision: 0, now: 20.0)
        _ = tracker.ingestFrame(makeFrame(seq: 1, generation: 3, layoutRevision: 0, timestamp: 20.0, luma: flatGrid(60)), now: 20.0)
        #expect(tracker.freshness(now: 20.05).freshForRereadOnly)

        // While ownAction is in flight, freshness is unknown (not freshForRereadOnly) and notices defer.
        _ = tracker.ingestWindowEvent(ObservationWindowEvent(kind: .ownActionStarted, timestamp: 20.1, sourcePID: 501, sourceWindowID: 7701), now: 20.1)
        #expect(tracker.isOwnActionInFlight)
        let duringOwnFreshness = tracker.freshness(now: 20.2)
        #expect(duringOwnFreshness.status == .unknownOwnActionInFlight)
        #expect(!duringOwnFreshness.freshForRereadOnly)
        #expect(duringOwnFreshness.pairing == .unknown)

        let deferred = tracker.ingestWindowEvent(ObservationWindowEvent(kind: .axLayoutChanged, timestamp: 20.2, sourcePID: 501, sourceWindowID: 7701), now: 20.2)
        #expect(deferred.route == .ignoreLocal)
        #expect(tracker.metrics.ownActionEventsDeferred == 1)

        // Exceeding the bound (20.1 + 0.5 = 20.6) expires suppression and invalidates freshness.
        let expiredFreshness = tracker.freshness(now: 20.7)
        #expect(expiredFreshness.status == .invalidated)
        #expect(!expiredFreshness.freshForRereadOnly)
        let noticeAfterTimeout = tracker.ingestWindowEvent(ObservationWindowEvent(kind: .axLayoutChanged, timestamp: 20.75, sourcePID: 501, sourceWindowID: 7701), now: 20.75)
        #expect(!tracker.isOwnActionInFlight)
        #expect(noticeAfterTimeout.route == .recheckAXLocal)

        // Stop clears ownAction suppression immediately.
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 4, layoutRevision: 0, now: 30.0)
        _ = tracker.ingestWindowEvent(ObservationWindowEvent(kind: .ownActionStarted, timestamp: 30.1, sourcePID: 501, sourceWindowID: 7701), now: 30.1)
        #expect(tracker.isOwnActionInFlight)
        let stopped = tracker.ingestWindowEvent(ObservationWindowEvent(kind: .stopRequested, timestamp: 30.2, sourcePID: 501, sourceWindowID: 7701), now: 30.2)
        #expect(!tracker.isOwnActionInFlight)
        #expect(stopped.route == .invalidateAndBlock(.scopeRevoked))
        #expect(tracker.isRevoked)
    }

    @Test func canopy294NegativeProbesSameTupleRebindOverlayStopHoldMovePreMissedPairAndPartialAX() {
        // 1. Same-tuple rebind cannot clear Stop/revocation or erase resume cutoff.
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10.0)
        _ = tracker.ingestWindowEvent(
            ObservationWindowEvent(kind: .stopRequested, timestamp: 10.1, sourcePID: 999, isOverlaySource: true),
            now: 10.1
        )
        // 2. Overlay-sourced Stop MUST NEVER be filtered out.
        #expect(tracker.isRevoked)
        #expect(tracker.metrics.overlayEventsIgnored == 0)

        let sameTupleAfterStop = tracker.bind(
            scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10.2
        )
        #expect(sameTupleAfterStop.route == .invalidateAndBlock(.scopeRevoked))
        #expect(tracker.isRevoked)

        // Fresh native generation after Stop succeeds, but pre-cutoff evidence stays rejected.
        let reboundAfterStop = tracker.bind(
            scopeID: scopeID, scope: editorScope, captureGeneration: 6, layoutRevision: 2, now: 10.3
        )
        #expect(reboundAfterStop.route == .observeUpdated)
        let preCutoffAX = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(
                scopeID: scopeID, captureGeneration: 6, layoutRevision: 2,
                timestamp: 10.25, scope: editorScope,
                elements: [AXElementSnapshot(ref: 1, role: "AXButton", label: "Save", frame: [120, 120, 80, 30])]
            ),
            now: 10.35
        )
        #expect(preCutoffAX.route == .invalidateAndBlock(.staleGeneration))
        #expect(tracker.lastAXIdentity == nil)

        // 3. Move during hold MUST NOT be lost on captureResumed.
        _ = tracker.ingestWindowEvent(
            ObservationWindowEvent(kind: .captureHeld(reason: .captureHeld), timestamp: 11.0, sourcePID: 501, sourceWindowID: 7701),
            now: 11.0
        )
        _ = tracker.ingestWindowEvent(
            ObservationWindowEvent(kind: .windowMoved(bounds: editorScope.bounds.offsetBy(dx: 24, dy: 0), display: retina), timestamp: 11.1, sourcePID: 501, sourceWindowID: 7701),
            now: 11.1
        )
        let resumeAfterMoveInHold = tracker.ingestWindowEvent(
            ObservationWindowEvent(kind: .captureResumed(captureGeneration: 7), timestamp: 11.2, sourcePID: 501, sourceWindowID: 7701),
            now: 11.2
        )
        #expect(resumeAfterMoveInHold.route == .invalidateAndBlock(.windowMoved))
        #expect(tracker.invalidationReason == .windowMoved)

        // 4. Pre-missed-event frame + AX pair MUST be rejected after eventsCoalescedOrMissed.
        let recoveredScope = WindowCaptureScope(
            pid: 501, bundle: editorScope.bundle, windowID: 7701,
            bounds: editorScope.bounds.offsetBy(dx: 24, dy: 0), display: retina
        )
        tracker.bind(scopeID: scopeID, scope: recoveredScope, captureGeneration: 7, layoutRevision: 3, now: 20.0)
        let btn = AXElementSnapshot(ref: 1, role: "AXButton", label: "Save", frame: [144, 120, 80, 30])
        _ = tracker.ingestWindowEvent(
            ObservationWindowEvent(kind: .eventsCoalescedOrMissed, timestamp: 20.5, sourcePID: 501, sourceWindowID: 7701),
            now: 20.5
        )
        _ = tracker.ingestFrame(
            makeFrame(seq: 1, generation: 7, layoutRevision: 3, timestamp: 20.4, scope: recoveredScope, luma: flatGrid(50)),
            now: 20.55
        )
        let preMissedAX = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(scopeID: scopeID, captureGeneration: 7, layoutRevision: 3, timestamp: 20.45, scope: recoveredScope, elements: [btn]),
            now: 20.55
        )
        #expect(preMissedAX.route == .invalidateAndBlock(.staleGeneration))
        #expect(tracker.lastFrameIdentity == nil)
        #expect(tracker.lastAXIdentity == nil)
        #expect(!tracker.freshness(now: 20.6).freshForRereadOnly)

        // 5. Partial/truncated AX scan MUST NEVER pair with a fresh frame or clear missed-event state.
        _ = tracker.ingestFrame(
            makeFrame(seq: 2, generation: 7, layoutRevision: 3, timestamp: 20.6, scope: recoveredScope, luma: flatGrid(50)),
            now: 20.6
        )
        let partialAX = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(
                scopeID: scopeID, captureGeneration: 7, layoutRevision: 3,
                timestamp: 20.65, scope: recoveredScope, elements: [btn], scanStatus: "truncated"
            ),
            now: 20.65
        )
        #expect(partialAX.route == .recheckAXLocal)
        #expect(tracker.lastAXIdentity == nil)
        #expect(tracker.freshness(now: 20.7).pairing == .unknown)
        #expect(!tracker.freshness(now: 20.7).freshForRereadOnly)

        // Complete post-cutoff AX now clears missed-event state and pairs cleanly.
        let completeAX = tracker.ingestAXSnapshot(
            LocalAXObservationSnapshot(
                scopeID: scopeID, captureGeneration: 7, layoutRevision: 3,
                timestamp: 20.75, scope: recoveredScope, elements: [btn], scanStatus: "complete"
            ),
            now: 20.75
        )
        #expect(completeAX.route == .observeUpdated)
        #expect(tracker.freshness(now: 20.8).pairing == .paired)
        #expect(tracker.freshness(now: 20.8).freshForRereadOnly)
    }

    @Test func o1BlockersMonotonicRetiredHighWaterOwnActionCutoffsAndOwnOverlayActivation() {
        func ax(_ gen: UInt64, _ ts: Double, layout: UInt64 = 2) -> LocalAXObservationSnapshot {
            .init(scopeID: scopeID, captureGeneration: gen, layoutRevision: layout, timestamp: ts, scope: editorScope, elements: [])
        }
        func ev(_ kind: ObservationWindowEvent.Kind, _ ts: Double, pid: pid_t = 501, overlay: Bool = false) -> ObservationWindowEvent {
            .init(kind: kind, timestamp: ts, sourcePID: pid, sourceWindowID: 7701, isOverlaySource: overlay)
        }

        // 1a: Stop at 5/2, then older 4/2 bind must NOT undo Stop.
        var t1a = LocalObservationTracker()
        t1a.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
        t1a.ingestWindowEvent(ev(.stopRequested, 10.2), now: 10.2)
        t1a.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 4, layoutRevision: 2, now: 10.3)
        #expect(t1a.isRevoked)

        // 1b: Stop at 5/2, bind 6/2, Stop at 6/2, then bind 5/2 must stay revoked and reject AX at 5/2.
        var t1b = LocalObservationTracker()
        t1b.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
        t1b.ingestWindowEvent(ev(.stopRequested, 10.2), now: 10.2)
        t1b.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 6, layoutRevision: 2, now: 10.3)
        #expect(!t1b.isRevoked)
        t1b.ingestWindowEvent(ev(.stopRequested, 10.4), now: 10.4)
        t1b.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10.5)
        t1b.ingestAXSnapshot(ax(5, 10.55), now: 10.6)
        #expect(t1b.isRevoked && !t1b.freshness(now: 10.6).freshForRereadOnly)

        // 2: AX read during timed-out own action must be rejected after expiry.
        var t2 = LocalObservationTracker()
        t2.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
        t2.ingestWindowEvent(ev(.ownActionStarted, 10.2), now: 10.2)
        let expired = 10.2 + t2.config.maxOwnActionSuppressionSeconds + 0.1
        t2.ingestAXSnapshot(ax(5, expired - 0.3), now: expired)
        #expect(!t2.freshness(now: expired).freshForRereadOnly)
        #expect(t2.lastAXIdentity == nil)

        // 3: Pre-action AX must not be fresh after ownActionFinished, with no caller afterWriteTimestamp.
        var t3 = LocalObservationTracker()
        t3.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
        t3.ingestAXSnapshot(ax(5, 10.1), now: 10.1)
        t3.ingestWindowEvent(ev(.ownActionStarted, 10.2), now: 10.2)
        t3.ingestWindowEvent(ev(.axLayoutChanged, 10.25), now: 10.25)
        t3.ingestWindowEvent(ev(.ownActionFinished, 10.3), now: 10.3)
        #expect(!t3.freshness(now: 10.35).freshForRereadOnly)
        #expect(t3.lastAXIdentity == nil)
        // Replaying pre-action AX after finish is also rejected; fresh post-finish AX succeeds.
        t3.ingestAXSnapshot(ax(5, 10.25), now: 10.35)
        #expect(t3.lastAXIdentity == nil)
        t3.ingestAXSnapshot(ax(5, 10.4), now: 10.4)
        #expect(t3.freshness(now: 10.45).freshForRereadOnly)

        // Non-blocking note: activation of verified ownOverlayPID is ignored; Stop from overlay still revokes;
        // activation of another PID still revokes.
        var tOverlay = LocalObservationTracker(ownOverlayPID: 9999)
        tOverlay.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
        let hudClick = tOverlay.ingestWindowEvent(ev(.appActivated(pid: 9999, bundleID: "com.canopy.app"), 10.1, pid: 9999, overlay: true), now: 10.1)
        #expect(hudClick.route == .ignoreLocal && !tOverlay.isRevoked)
        let otherApp = tOverlay.ingestWindowEvent(ev(.appActivated(pid: 8888, bundleID: "com.apple.Safari"), 10.2, pid: 8888, overlay: false), now: 10.2)
        #expect(otherApp.route == .invalidateAndBlock(.scopeRevoked) && tOverlay.isRevoked)

        var tOverlayStop = LocalObservationTracker(ownOverlayPID: 9999)
        tOverlayStop.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
        let stopFromHUD = tOverlayStop.ingestWindowEvent(ev(.stopRequested, 10.1, pid: 9999, overlay: true), now: 10.1)
        #expect(stopFromHUD.route == .invalidateAndBlock(.scopeRevoked) && tOverlayStop.isRevoked)

        // 1c: Monotonic high-water across ALL binds even without Stop/invalidation (5 -> 6 -> 5 rollback rejected).
        var t1c = LocalObservationTracker()
        for gen: UInt64 in [5, 6, 5] {
            t1c.bind(scopeID: scopeID, scope: editorScope, captureGeneration: gen, layoutRevision: 2, now: 10)
        }
        #expect(t1c.captureGeneration == 6)
        t1c.ingestAXSnapshot(ax(5, 10.1), now: 10.2)
        #expect(t1c.lastAXIdentity == nil)

        // Preserve resume control without Stop: pre-resume AX rejected, fresh post-resume AX accepted.
        var tResume = LocalObservationTracker()
        tResume.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 6, layoutRevision: 2, now: 11)
        tResume.ingestWindowEvent(ev(.captureHeld(reason: .captureHeld), 11.1), now: 11.1)
        tResume.ingestWindowEvent(ev(.captureResumed(captureGeneration: 7), 11.2), now: 11.2)
        tResume.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 7, layoutRevision: 2, now: 11.3)
        for stamp in [11.15, 11.4] {
            tResume.ingestAXSnapshot(ax(7, stamp), now: 11.4)
            #expect((tResume.lastAXIdentity != nil) == (stamp == 11.4))
        }
    }

    @Test func pr298ReviewFindingsInvalidateOnChangeSignalsSettleSingleFrameAndIgnoreDuplicateMove() {
        let btn = AXElementSnapshot(ref: 1, role: "AXButton", label: "Save", frame: [120, 120, 80, 30])
        func ax(_ gen: UInt64, _ ts: Double, layout: UInt64 = 1, scope: WindowCaptureScope? = nil) -> LocalAXObservationSnapshot {
            .init(scopeID: scopeID, captureGeneration: gen, layoutRevision: layout, timestamp: ts, scope: scope ?? editorScope, elements: [btn])
        }

        // Finding 1: layout/value/dialog/visual changes clear lastAXIdentity, require reread,
        // and cannot be cleared by a frame alone or delayed pre-signal AX.
        for kind: ObservationWindowEvent.Kind in [
            .axLayoutChanged,
            .axValueChanged(elementRef: 1),
            .sheetOrDialogAppeared(role: "AXSheet", title: "Confirm", bounds: CGRect(x: 200, y: 200, width: 200, height: 100)),
            .sheetOrDialogDismissed
        ] {
            var t = LocalObservationTracker()
            t.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 4, layoutRevision: 1, now: 10.0)
            _ = t.ingestFrame(makeFrame(seq: 1, generation: 4, layoutRevision: 1, timestamp: 10.0, luma: flatGrid(40)), now: 10.0)
            _ = t.ingestAXSnapshot(ax(4, 10.05), now: 10.05)
            #expect(t.freshness(now: 10.08).freshForRereadOnly)

            let evDecision = t.ingestWindowEvent(
                ObservationWindowEvent(kind: kind, timestamp: 10.1, sourcePID: 501, sourceWindowID: 7701),
                now: 10.1
            )
            #expect(!evDecision.freshness.freshForRereadOnly)
            #expect(t.lastAXIdentity == nil)

            // Frame alone does NOT clear reread requirement.
            _ = t.ingestFrame(makeFrame(seq: 2, generation: 4, layoutRevision: 1, timestamp: 10.15, luma: flatGrid(40)), now: 10.15)
            #expect(!t.freshness(now: 10.16).freshForRereadOnly)

            // Delayed pre-signal AX does NOT clear reread requirement.
            _ = t.ingestAXSnapshot(ax(4, 10.09), now: 10.17)
            #expect(t.lastAXIdentity == nil)
            #expect(!t.freshness(now: 10.18).freshForRereadOnly)

            // Strictly newer complete AX clears reread requirement and pairs cleanly.
            _ = t.ingestAXSnapshot(ax(4, 10.2), now: 10.2)
            #expect(t.freshness(now: 10.22).freshForRereadOnly)
        }

        // Finding 2: Single changed frame followed by upstream deduplication (no confirming repeat)
        // settles after visualSettleSeconds and reports escalation + invalidates stale AX.
        var tSettle = LocalObservationTracker(config: LocalObservationConfig(visualSettleSeconds: 0.35))
        tSettle.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 2, layoutRevision: 1, now: 1.0)
        _ = tSettle.ingestFrame(makeFrame(seq: 1, generation: 2, layoutRevision: 1, timestamp: 1.0, luma: flatGrid(30)), now: 1.0)
        _ = tSettle.ingestAXSnapshot(ax(2, 1.02), now: 1.02)

        var dialogGrid = flatGrid(30)
        paintRect(in: &dialogGrid, cols: 10...13, rows: 10...13, luma: 240)
        let firstDialog = tSettle.ingestFrame(makeFrame(seq: 2, generation: 2, layoutRevision: 1, timestamp: 1.1, luma: dialogGrid), now: 1.1)
        #expect(firstDialog.route == .ignoreLocal)
        #expect(tSettle.checkPendingVisualChange(now: 1.3) == nil)
        #expect(!tSettle.freshness(now: 1.5).freshForRereadOnly)

        let settled = tSettle.checkPendingVisualChange(now: 1.5)
        #expect(settled?.route == .escalateSemantic(reason: "unexpected_visual_region"))
        #expect(settled?.sceneNotice?.kind == .dialogAppeared)
        #expect(tSettle.lastAXIdentity == nil)
        #expect(settled?.freshness.freshForRereadOnly == false)

        // Pending visual change is cleared on Stop.
        tSettle.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 3, layoutRevision: 1, now: 2.0)
        _ = tSettle.ingestFrame(makeFrame(seq: 3, generation: 3, layoutRevision: 1, timestamp: 2.0, luma: flatGrid(30)), now: 2.0)
        _ = tSettle.ingestFrame(makeFrame(seq: 4, generation: 3, layoutRevision: 1, timestamp: 2.1, luma: dialogGrid), now: 2.1)
        _ = tSettle.ingestWindowEvent(ObservationWindowEvent(kind: .stopRequested, timestamp: 2.15, sourcePID: 501, sourceWindowID: 7701), now: 2.15)
        #expect(tSettle.checkPendingVisualChange(now: 3.0) == nil)

        // Finding 3: Late/duplicate move or resize matching current bound scope after recovery is ignored.
        var tDupMove = LocalObservationTracker()
        tDupMove.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 6, layoutRevision: 3, now: 5.0)
        _ = tDupMove.ingestFrame(makeFrame(seq: 1, generation: 6, layoutRevision: 3, timestamp: 5.0, luma: flatGrid(50)), now: 5.0)
        _ = tDupMove.ingestAXSnapshot(ax(6, 5.02, layout: 3), now: 5.02)
        let dupMove = tDupMove.ingestWindowEvent(
            ObservationWindowEvent(kind: .windowMoved(bounds: editorScope.bounds, display: retina), timestamp: 5.05, sourcePID: 501, sourceWindowID: 7701),
            now: 5.05
        )
        #expect(dupMove.route == .ignoreLocal)
        #expect(tDupMove.invalidationReason == nil)
        #expect(tDupMove.freshness(now: 5.06).freshForRereadOnly)

        // Genuine move still invalidates as before.
        let realMove = tDupMove.ingestWindowEvent(
            ObservationWindowEvent(kind: .windowMoved(bounds: editorScope.bounds.offsetBy(dx: 20, dy: 0), display: retina), timestamp: 5.1, sourcePID: 501, sourceWindowID: 7701),
            now: 5.1
        )
        #expect(realMove.route == .recheckAXLocal)
        #expect(tDupMove.invalidationReason == .windowMoved)
    }

    @Test func o1Findings11To13DeferredNoticePartialScanAndGridChange() {
        func ax(_ gen: UInt64, _ ts: Double, layout: UInt64 = 2, status: String = "complete") -> LocalAXObservationSnapshot {
            LocalAXObservationSnapshot(
                scopeID: scopeID,
                captureGeneration: gen,
                layoutRevision: layout,
                timestamp: ts,
                scope: editorScope,
                elements: [AXElementSnapshot(ref: 1, role: "AXButton", label: "Apply", frame: [300, 240, 100, 80])],
                scanStatus: status
            )
        }
        func bound() -> LocalObservationTracker {
            var t = LocalObservationTracker()
            t.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10.0)
            _ = t.ingestFrame(makeFrame(seq: 1, generation: 5, layoutRevision: 2, timestamp: 10.01, luma: flatGrid(30)), now: 10.01)
            _ = t.ingestAXSnapshot(ax(5, 10.02), now: 10.02)
            return t
        }

        // 11: Deferred AX notice during own action followed by ownActionFinished and frame alone
        // must NOT report freshForRereadOnly until a fresh complete AX snapshot arrives.
        var tDeferred = bound()
        _ = tDeferred.ingestWindowEvent(ObservationWindowEvent(kind: .ownActionStarted, timestamp: 10.1, sourcePID: 501, sourceWindowID: 7701), now: 10.1)
        _ = tDeferred.ingestWindowEvent(ObservationWindowEvent(kind: .axLayoutChanged, timestamp: 10.15, sourcePID: 501, sourceWindowID: 7701), now: 10.15)
        let fin = tDeferred.ingestWindowEvent(ObservationWindowEvent(kind: .ownActionFinished, timestamp: 10.2, sourcePID: 501, sourceWindowID: 7701), now: 10.2)
        #expect(fin.route == .recheckAXLocal)
        _ = tDeferred.ingestFrame(makeFrame(seq: 2, generation: 5, layoutRevision: 2, timestamp: 10.25, luma: flatGrid(30)), now: 10.25)
        #expect(!tDeferred.freshness(now: 10.26).freshForRereadOnly)

        // 12: Partial AX scan drops AX and requires re-read; earlier frame alone must NOT stay fresh.
        var tPartial = bound()
        let partial = tPartial.ingestAXSnapshot(ax(5, 10.1, status: "partial"), now: 10.1)
        #expect(partial.route == .recheckAXLocal)
        #expect(!tPartial.freshness(now: 10.11).freshForRereadOnly)

        // 13: Grid size change while a visual change is pending clears pendingVisualChange so
        // checkPendingVisualChange cannot restore the old-size baseline and blind later changes.
        var tGrid = bound()
        var dialogGrid = flatGrid(30)
        paintRect(in: &dialogGrid, cols: 10...13, rows: 10...13, luma: 240)
        _ = tGrid.ingestFrame(makeFrame(seq: 2, generation: 5, layoutRevision: 2, timestamp: 10.1, luma: dialogGrid), now: 10.1)
        func big(_ seq: UInt32, _ ts: Double, _ v: UInt8) -> LocalFrameSample {
            LocalFrameSample(
                scopeID: scopeID,
                sequence: seq,
                captureGeneration: 5,
                layoutRevision: 2,
                timestamp: ts,
                scope: editorScope,
                gridWidth: 32,
                gridHeight: 32,
                luma: Array(repeating: v, count: 1024)
            )
        }
        var regressed = tGrid
        regressed.ingestAXSnapshot(ax(5, 10.25), now: 10.25)
        regressed.ingestFrame(big(3, 10.18, 30), now: 10.20)
        regressed.ingestAXSnapshot(ax(5, 10.25), now: 10.26)
        #expect(regressed.lastAXIdentity == nil)
        #expect(!regressed.freshness(now: 10.26).freshForRereadOnly)
        regressed.ingestAXSnapshot(ax(5, 10.27), now: 10.27)
        let recovered = regressed.freshness(now: 10.28)
        #expect(recovered.freshForRereadOnly && recovered.pairing == .paired)

        var unchanged = bound()
        unchanged.ingestFrame(big(2, 10.1, 30), now: 10.1)
        #expect(unchanged.freshness(now: 10.11).freshForRereadOnly)

        #expect(!tGrid.freshness(now: 10.11).freshForRereadOnly)
        let reset = tGrid.ingestFrame(big(3, 10.2, 30), now: 10.21)
        #expect(reset.route == .recheckAXLocal)
        #expect(!reset.freshness.freshForRereadOnly)
        for stamp in [10.09, 10.2, 10.21] {
            tGrid.ingestAXSnapshot(ax(5, stamp), now: 10.22)
            #expect(tGrid.lastAXIdentity == nil)
            #expect(!tGrid.freshness(now: 10.23).freshForRereadOnly)
        }
        tGrid.ingestAXSnapshot(ax(5, 10.24), now: 10.24)
        #expect(tGrid.freshness(now: 10.25).freshForRereadOnly)
        #expect(tGrid.freshness(now: 10.25).pairing == .paired)
        #expect(tGrid.checkPendingVisualChange(now: 10.6) == nil)
        _ = tGrid.ingestFrame(big(4, 10.7, 220), now: 10.7)
        let afterGrid = tGrid.ingestFrame(big(5, 10.8, 220), now: 10.8)
        #expect(afterGrid.visualChange?.kind == .largeSceneChange)
        #expect(LocalObservationConfig(visualSettleSeconds: 999.0).visualSettleSeconds == 1.0)
        #expect(LocalObservationConfig(visualSettleSeconds: .nan).visualSettleSeconds == 0.35)
    }

    @Test func badDeliveryCannotReplayWindowEvidenceAndFreshPairRecovers() {
        func frame(_ seq: UInt32, _ timestamp: Double, generation: UInt64 = 5) -> LocalFrameSample {
            makeFrame(seq: seq, generation: generation, layoutRevision: 2, timestamp: timestamp, luma: flatGrid(30))
        }
        func ax(_ timestamp: Double, generation: UInt64 = 5) -> LocalAXObservationSnapshot {
            .init(scopeID: scopeID, captureGeneration: generation, layoutRevision: 2, timestamp: timestamp,
                  scope: editorScope, elements: [])
        }
        let move = ObservationWindowEvent.Kind.windowMoved(bounds: editorScope.bounds.offsetBy(dx: 40, dy: 0), display: nil)
        for (kind, eventTime, cutoff) in [(move, 9.95, 10.04), (.eventsCoalescedOrMissed, 10.05, 10.05)] {
            for delivery in [Double.nan, .infinity, -.infinity, 9.0, 10.01] {
                var tracker = LocalObservationTracker()
                tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
                tracker.ingestFrame(frame(1, 10.01), now: 10.04)
                tracker.ingestAXSnapshot(ax(10.02), now: 10.03)
                let event = ObservationWindowEvent(kind: kind, timestamp: eventTime, sourcePID: 501, sourceWindowID: 7701)
                tracker.ingestWindowEvent(event, now: delivery)
                for stale in [9.94, 10.0, 10.03, cutoff] {
                    tracker.ingestFrame(frame(2, stale), now: 10.06)
                    tracker.ingestAXSnapshot(ax(stale), now: 10.07)
                    #expect(tracker.lastFrameIdentity == nil)
                    #expect(tracker.lastAXIdentity == nil)
                    #expect(!tracker.freshness(now: 10.08).freshForRereadOnly)
                }
                let generation: UInt64
                if case .eventsCoalescedOrMissed = kind {
                    // With no reliable delivery or geometry, only a new native tuple can recover.
                    generation = 6
                    tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: generation,
                                 layoutRevision: 2, now: 10.08)
                } else {
                    generation = 5
                }
                tracker.ingestFrame(frame(3, 10.09, generation: generation), now: 10.09)
                #expect(!tracker.freshness(now: 10.09).freshForRereadOnly)
                tracker.ingestAXSnapshot(ax(10.10, generation: generation), now: 10.10)
                let recovered = tracker.freshness(now: 10.11)
                #expect(recovered.pairing == .paired && recovered.freshForRereadOnly)
            }
        }
    }

    @Test func malformedNoticeClocksRequireNewNativeEvidenceWithoutPoisoningRebind() {
        let kinds: [ObservationWindowEvent.Kind] = [
            .axLayoutChanged, .axValueChanged(elementRef: nil), .axFocusChanged(elementRef: nil),
            .sheetOrDialogAppeared(role: "AXSheet", title: "Save", bounds: nil), .sheetOrDialogDismissed,
            .ownActionFinished, .eventsCoalescedOrMissed
        ]
        func event(_ kind: ObservationWindowEvent.Kind, _ timestamp: Double) -> ObservationWindowEvent {
            .init(kind: kind, timestamp: timestamp, sourcePID: 501, sourceWindowID: 7701)
        }
        for kind in kinds {
            for (stamp, delivery) in [(10.2, Double.nan), (10.2, .infinity), (10.2, -.infinity),
                                      (10.2, 9.0), (9.9, 10.01), (.nan, 10.2), (.infinity, 10.2),
                                      (70.2, 10.2), (1e12, 10.2)] {
                var tracker = LocalObservationTracker()
                func bind(_ gen: UInt64, _ time: Double) {
                    tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: gen, layoutRevision: 2, now: time)
                }
                func pair(_ gen: UInt64, _ stamp: Double, _ now: Double) {
                    tracker.ingestFrame(makeFrame(seq: 1, generation: gen, layoutRevision: 2,
                                                  timestamp: stamp, luma: flatGrid(30)), now: now)
                    tracker.ingestAXSnapshot(.init(scopeID: scopeID, captureGeneration: gen, layoutRevision: 2,
                                                   timestamp: stamp, scope: editorScope, elements: []), now: now)
                }
                bind(5, 10)
                pair(5, 10.02, 10.02)
                if case .ownActionFinished = kind {
                    tracker.ingestWindowEvent(event(.ownActionStarted, 10.04), now: 10.04)
                }
                let result = tracker.ingestWindowEvent(event(kind, stamp), now: delivery)
                #expect(result.route == .invalidateAndBlock(.staleGeneration))
                #expect(!tracker.isOwnActionInFlight)
                pair(5, 10.1, 10.25)
                #expect(!tracker.freshness(now: 10.26).freshForRereadOnly)
                bind(5, 10.27)
                pair(5, 10.28, 10.28)
                #expect(!tracker.freshness(now: 10.29).freshForRereadOnly)
                bind(6, 10.3)
                pair(6, 10.3, 10.31)
                #expect(!tracker.freshness(now: 10.32).freshForRereadOnly)
                pair(6, 10.4, 10.4)
                let recovered = tracker.freshness(now: 10.41)
                #expect(recovered.freshForRereadOnly && recovered.pairing == .paired)
            }
        }
    }

    @Test func malformedClocksCannotSuppressSafetyEvents() {
        for kind: ObservationWindowEvent.Kind in [.stopRequested, .consentRevoked, .captureHeld(reason: .captureHeld)] {
            for bad in [Double.nan, .infinity, -.infinity, 9.0] {
                var tracker = LocalObservationTracker()
                tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
                tracker.ingestWindowEvent(.init(kind: kind, timestamp: 1e12, sourcePID: 501,
                                                sourceWindowID: 7701, isOverlaySource: true), now: bad)
                if case .captureHeld = kind {
                    #expect(tracker.isHeld)
                } else {
                    #expect(tracker.isRevoked)
                }
            }
        }
    }

    @Test func excessiveThresholdCannotHideFortyPointTargetMovement() {
        var tracker = LocalObservationTracker(config: .init(targetMoveThresholdPt: 48))
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
        func button(_ x: Double) -> AXElementSnapshot {
            .init(ref: 1, role: "AXButton", label: "Apply", frame: [x, 240, 100, 80])
        }
        _ = tracker.trackTarget(id: "apply", element: button(300), timestamp: 10.01)
        let result = tracker.ingestAXSnapshot(
            .init(scopeID: scopeID, captureGeneration: 5, layoutRevision: 2, timestamp: 10.1,
                  scope: editorScope, elements: [button(340)]), now: 10.1
        )
        #expect(result.route == .recheckAXLocal)
        #expect(result.sceneNotice?.kind == .moved)
        #expect(tracker.trackedTarget?.currentFrame.minX == 340)
    }

    @Test func invalidationPreservesLastReceiptThroughLateRebind() {
        let moved = editorScope.bounds.offsetBy(dx: 40, dy: 0)
        let kinds: [ObservationWindowEvent.Kind] = [
            .stopRequested, .consentRevoked, .captureHeld(reason: .captureHeld),
            .windowClosed, .windowMinimized, .windowHidden, .secureContentDetected(detail: "secure"),
            .appActivated(pid: 77, bundleID: "com.example.Other"),
            .windowMoved(bounds: moved, display: nil), .windowResized(bounds: moved, display: nil)
        ]
        for kind in kinds {
            for time in [9.0, Double.nan, -.infinity] {
                for ownAction in [false, true] {
                    var tracker = LocalObservationTracker()
                    tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
                    tracker.ingestFrame(makeFrame(seq: 1, generation: 5, layoutRevision: 2,
                                                  timestamp: 10.01, luma: flatGrid(30)), now: 10.02)
                    if ownAction {
                        tracker.ingestWindowEvent(.init(kind: .ownActionStarted, timestamp: 10.03,
                                                        sourcePID: 501, sourceWindowID: 7701), now: 10.03)
                    }
                    tracker.ingestWindowEvent(.init(kind: kind, timestamp: time, sourcePID: 501,
                                                    sourceWindowID: 7701), now: time)
                    tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 6, layoutRevision: 2, now: 10.01)
                    let cutoff = ownAction ? 10.03 : 10.02
                    for stamp in [10.015, cutoff, 10.06] {
                        tracker.ingestFrame(makeFrame(seq: 2, generation: 6, layoutRevision: 2,
                                                      timestamp: stamp, luma: flatGrid(30)), now: 10.06)
                        tracker.ingestAXSnapshot(.init(scopeID: scopeID, captureGeneration: 6, layoutRevision: 2,
                                                       timestamp: stamp, scope: editorScope, elements: []), now: 10.06)
                        #expect((tracker.lastFrameIdentity != nil) == (stamp > cutoff))
                        #expect((tracker.lastAXIdentity != nil) == (stamp > cutoff))
                        #expect(tracker.freshness(now: 10.07).freshForRereadOnly == (stamp > cutoff))
                    }
                }
            }
        }
    }

    @Test func independentWindowRecoveriesSurviveInvalidationAndReturn() {
        let other = WindowCaptureScope(pid: editorScope.pid, bundle: editorScope.bundle, windowID: 8802,
                                       bounds: editorScope.bounds, display: editorScope.display)
        var tracker = LocalObservationTracker()
        for (scope, time) in [(editorScope, 10.0), (other, 10.1)] {
            tracker.bind(scopeID: scopeID, scope: scope, captureGeneration: 5, layoutRevision: 2, now: time)
            tracker.ingestWindowEvent(.init(kind: .eventsCoalescedOrMissed, timestamp: time + 0.01,
                                            sourcePID: scope.pid, sourceWindowID: scope.windowID), now: time + 0.01)
        }
        tracker.ingestAXSnapshot(.init(scopeID: scopeID, captureGeneration: 5, layoutRevision: 2,
                                       timestamp: 10.15, scope: other, elements: []), now: 10.2)
        tracker.ingestWindowEvent(.init(kind: .windowHidden, timestamp: .nan,
                                        sourcePID: other.pid, sourceWindowID: other.windowID), now: .nan)
        for (scope, time) in [(editorScope, 10.3), (other, 10.4)] {
            tracker.bind(scopeID: scopeID, scope: scope, captureGeneration: 6, layoutRevision: 2, now: 10.12)
            tracker.ingestAXSnapshot(.init(scopeID: scopeID, captureGeneration: 6, layoutRevision: 2,
                                           timestamp: 10.2, scope: scope, elements: []), now: time)
            #expect(tracker.lastAXIdentity == nil)
            tracker.ingestAXSnapshot(.init(scopeID: scopeID, captureGeneration: 6, layoutRevision: 2,
                                           timestamp: time, scope: scope, elements: []), now: time)
            #expect(!tracker.freshness(now: time).freshForRereadOnly)
            tracker.ingestFrame(.init(scopeID: scopeID, sequence: 2, captureGeneration: 6, layoutRevision: 2,
                                      timestamp: time, scope: scope, gridWidth: 16, gridHeight: 16,
                                      luma: flatGrid(30)), now: time)
            #expect(tracker.freshness(now: time).freshForRereadOnly)
        }
    }

    @Test(arguments: [false, true])
    func onlyFreshPairsReleaseRecoveryOnRebind(delayedMove: Bool) {
        let move = ObservationWindowEvent.Kind.windowMoved(bounds: editorScope.bounds.offsetBy(dx: 40, dy: 0), display: nil)
        let event = ObservationWindowEvent(kind: delayedMove ? move : .eventsCoalescedOrMissed,
                                           timestamp: delayedMove ? 9.95 : 10.05, sourcePID: 501, sourceWindowID: 7701)
        // The first sample is at 10.10. The default skew limit is inclusive at 0.75 seconds.
        let cases: [(Double, ObservationFreshnessState.Status)] = [
            (10.12, .fresh), (10.85, .fresh), (10.85.nextUp, .crossModalSkewExceeded),
            (11.00, .crossModalSkewExceeded)
        ]
        for axFirst in [false, true] {
            for (second, expected) in cases + [(15.0, axFirst ? .staleAX : .staleFrame)] {
                var tracker = LocalObservationTracker()
                tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
                tracker.ingestWindowEvent(event, now: 10.05)
                func read(ax: Bool, generation: UInt64, time: Double) {
                    if ax {
                        tracker.ingestAXSnapshot(.init(scopeID: scopeID, captureGeneration: generation, layoutRevision: 2,
                                                       timestamp: time, scope: editorScope, elements: []), now: time)
                    } else {
                        tracker.ingestFrame(makeFrame(seq: 1, generation: generation, layoutRevision: 2,
                                                      timestamp: time, luma: flatGrid(30)), now: time)
                    }
                }
                read(ax: axFirst, generation: 5, time: 10.10)
                read(ax: !axFirst, generation: 5, time: second)
                #expect(tracker.lastFrameIdentity != nil && tracker.lastAXIdentity != nil)
                #expect(tracker.freshness(now: second).status == expected)
                tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 6, layoutRevision: 2, now: second + 0.1)
                read(ax: true, generation: 6, time: second + 0.12)
                #expect(tracker.freshness(now: second + 0.12).freshForRereadOnly == (expected == .fresh),
                        "AX alone after rebind, first AX \(axFirst), second timestamp \(second)")
                read(ax: false, generation: 6, time: second + 0.13)
                #expect(tracker.freshness(now: second + 0.13).freshForRereadOnly)
                tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 7, layoutRevision: 2, now: second + 0.2)
                read(ax: true, generation: 7, time: second + 0.21)
                #expect(tracker.freshness(now: second + 0.21).freshForRereadOnly)
            }
        }
    }

    @Test func replacementPairStaysWithAffectedWindowAndScope() {
        let other = WindowCaptureScope(pid: editorScope.pid, bundle: editorScope.bundle, windowID: 8802,
                                       bounds: editorScope.bounds, display: editorScope.display)
        let move = ObservationWindowEvent.Kind.windowMoved(bounds: editorScope.bounds.offsetBy(dx: 40, dy: 0), display: nil)
        for (kind, stamp) in [(move, 9.95), (.eventsCoalescedOrMissed, 10.05)] {
            for (id, scope) in [(scopeID, other), (UUID(), editorScope), (UUID(), other)] {
                var tracker = LocalObservationTracker()
                tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
                tracker.ingestWindowEvent(.init(kind: kind, timestamp: stamp, sourcePID: 501,
                                                sourceWindowID: 7701), now: 10.05)
                tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 4, layoutRevision: 2, now: 10.06)
                tracker.ingestAXSnapshot(.init(scopeID: scopeID, captureGeneration: 5, layoutRevision: 2,
                                               timestamp: 10.07, scope: editorScope, elements: []), now: 10.07)
                #expect(!tracker.freshness(now: 10.08).freshForRereadOnly)
                tracker.bind(scopeID: id, scope: scope, captureGeneration: 1, layoutRevision: 2, now: 10.1)
                tracker.ingestAXSnapshot(.init(scopeID: id, captureGeneration: 1, layoutRevision: 2,
                                               timestamp: 10.11, scope: scope, elements: []), now: 10.11)
                #expect(tracker.freshness(now: 10.12).freshForRereadOnly)
                for axFirst in [true, false] {
                    var back = tracker
                    back.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 6, layoutRevision: 2, now: 10.2)
                    let ax = LocalAXObservationSnapshot(scopeID: scopeID, captureGeneration: 6, layoutRevision: 2,
                                                        timestamp: 10.21, scope: editorScope, elements: [])
                    let frame = makeFrame(seq: 1, generation: 6, layoutRevision: 2, timestamp: 10.21, luma: flatGrid(30))
                    if axFirst { back.ingestAXSnapshot(ax, now: 10.21) }
                    else { back.ingestFrame(frame, now: 10.21) }
                    #expect(!back.freshness(now: 10.22).freshForRereadOnly)
                    if axFirst { back.ingestFrame(frame, now: 10.23) }
                    else { back.ingestAXSnapshot(ax, now: 10.23) }
                    #expect(back.freshness(now: 10.24).freshForRereadOnly)
                }
            }
        }
    }

    @Test func item14LateIntermediateMovePredatingBindWithoutWeakeningSafety() {
        func ax(_ gen: UInt64, _ ts: Double, layout: UInt64 = 2) -> LocalAXObservationSnapshot {
            LocalAXObservationSnapshot(
                scopeID: scopeID,
                captureGeneration: gen,
                layoutRevision: layout,
                timestamp: ts,
                scope: editorScope,
                elements: [AXElementSnapshot(ref: 1, role: "AXButton", label: "Apply", frame: [300, 240, 100, 80])],
                scanStatus: "complete"
            )
        }
        func ev(_ kind: ObservationWindowEvent.Kind, _ ts: Double) -> ObservationWindowEvent {
            ObservationWindowEvent(kind: kind, timestamp: ts, sourcePID: 501, sourceWindowID: 7701)
        }
        func boundFresh() -> LocalObservationTracker {
            var t = LocalObservationTracker()
            t.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10.0)
            _ = t.ingestFrame(makeFrame(seq: 1, generation: 5, layoutRevision: 2, timestamp: 10.01, luma: flatGrid(30)), now: 10.01)
            _ = t.ingestAXSnapshot(ax(5, 10.02), now: 10.02)
            return t
        }

        var plain = LocalObservationTracker()
        plain.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
        plain.ingestAXSnapshot(ax(5, 10.02), now: 10.02)
        #expect(plain.freshness(now: 10.03).freshForRereadOnly)

        for axFirst in [true, false] {
            var missed = boundFresh()
            missed.ingestWindowEvent(ev(.eventsCoalescedOrMissed, 10.05), now: 10.05)
            missed.ingestWindowEvent(ev(.axLayoutChanged, 10.06), now: 10.06)
            let replacement = makeFrame(seq: 3, generation: 5, layoutRevision: 2, timestamp: 10.1, luma: flatGrid(30))
            if axFirst {
                missed.ingestAXSnapshot(ax(5, 10.1), now: 10.1)
                missed.ingestFrame(makeFrame(seq: 2, generation: 5, layoutRevision: 2, timestamp: 10.05,
                                             luma: flatGrid(30)), now: 10.11)
            } else {
                missed.ingestFrame(replacement, now: 10.1)
                missed.ingestAXSnapshot(ax(5, 10.05), now: 10.11)
            }
            #expect(!missed.freshness(now: 10.11).freshForRereadOnly)
            if axFirst {
                missed.ingestFrame(replacement, now: 10.12)
            } else {
                missed.ingestAXSnapshot(ax(5, 10.12), now: 10.12)
            }
            let recovered = missed.freshness(now: 10.13)
            #expect(recovered.freshForRereadOnly && recovered.pairing == .paired)
        }

        // Exact O1 item 14 repro: late intermediate move (ts=9.8) predating current bind (now=10.0).
        var tLate = boundFresh()
        let lateMove = tLate.ingestWindowEvent(
            ev(.windowMoved(bounds: editorScope.bounds.offsetBy(dx: -40, dy: 0), display: nil), 9.8),
            now: 10.05
        )
        #expect(lateMove.route == .recheckAXLocal)
        let rebound = tLate.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10.1)
        #expect(rebound.route == .invalidateAndBlock(.staleGeneration))
        _ = tLate.ingestFrame(makeFrame(seq: 2, generation: 5, layoutRevision: 2, timestamp: 10.15, luma: flatGrid(30)), now: 10.15)
        _ = tLate.ingestAXSnapshot(ax(5, 10.16), now: 10.16)
        #expect(tLate.freshness(now: 10.17).freshForRereadOnly)

        // A real move can occur between the scope read and bind, after both samples.
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10)
        func frame(_ seq: UInt32, _ timestamp: Double) -> LocalFrameSample {
            makeFrame(seq: seq, generation: 5, layoutRevision: 2, timestamp: timestamp, luma: flatGrid(30))
        }
        tracker.ingestFrame(frame(1, 9.91), now: 10.01)
        tracker.ingestAXSnapshot(ax(5, 9.92), now: 10.02)
        #expect(tracker.freshness(now: 10.03).freshForRereadOnly)
        let lateSame = tracker.ingestWindowEvent(
            ev(.windowMoved(bounds: editorScope.bounds.offsetBy(dx: -24, dy: 0), display: retina), 9.95),
            now: 10.05
        )
        #expect(lateSame.route == .recheckAXLocal)
        #expect(lateSame.sceneNotice?.kind == .unknownReread)
        #expect(tracker.invalidationReason == nil)
        #expect(!tracker.freshness(now: 10.06).freshForRereadOnly)
        tracker.ingestFrame(frame(2, 10.05), now: 10.07)
        tracker.ingestAXSnapshot(ax(5, 10.05), now: 10.07)
        #expect(tracker.lastFrameIdentity == nil)
        #expect(tracker.lastAXIdentity == nil)
        var axFirst = tracker
        axFirst.ingestAXSnapshot(ax(5, 10.08), now: 10.08)
        #expect(!axFirst.freshness(now: 10.09).freshForRereadOnly)
        axFirst.ingestFrame(frame(3, 10.05), now: 10.09)
        #expect(!axFirst.freshness(now: 10.09).freshForRereadOnly)
        axFirst.ingestFrame(frame(4, 10.10), now: 10.10)
        #expect(axFirst.freshness(now: 10.11).pairing == .paired)
        #expect(axFirst.freshness(now: 10.11).freshForRereadOnly)

        tracker.ingestFrame(frame(3, 10.08), now: 10.08)
        #expect(!tracker.freshness(now: 10.09).freshForRereadOnly)
        tracker.ingestAXSnapshot(ax(5, 10.1), now: 10.1)
        #expect(tracker.freshness(now: 10.11).pairing == .paired)
        #expect(tracker.freshness(now: 10.11).freshForRereadOnly)

        // Safety control: move at exact bind timestamp or after bind STILL invalidates.
        for moveTS in [10.0, 10.04] {
            var tReal = boundFresh()
            let real = tReal.ingestWindowEvent(
                ev(.windowMoved(bounds: editorScope.bounds.offsetBy(dx: -40, dy: 0), display: nil), moveTS),
                now: 10.05
            )
            #expect(real.route == .recheckAXLocal)
            #expect(tReal.invalidationReason == .windowMoved)
            #expect(!tReal.freshness(now: 10.06).freshForRereadOnly)
        }

        // Safety control: mixed-scale display change with old timestamp STILL invalidates.
        var tDisplay = boundFresh()
        let mixedDisplay = tDisplay.ingestWindowEvent(
            ev(.windowMoved(bounds: editorScope.bounds.offsetBy(dx: -40, dy: 0), display: external), 9.8),
            now: 10.05
        )
        #expect(mixedDisplay.route == .invalidateAndBlock(.displayScaleChanged))
        #expect(tDisplay.invalidationReason == .displayScaleChanged)

        // Safety control: non-finite timestamp on move (even when bounds match) STILL invalidates.
        var tNonFinite = boundFresh()
        let badTS = tNonFinite.ingestWindowEvent(
            ev(.windowMoved(bounds: editorScope.bounds.offsetBy(dx: -40, dy: 0), display: nil), .nan),
            now: 10.05
        )
        #expect(badTS.route == .recheckAXLocal)
        #expect(tNonFinite.invalidationReason == .windowMoved)

        var tDupNonFinite = boundFresh()
        let dupBadTS = tDupNonFinite.ingestWindowEvent(
            ev(.windowMoved(bounds: editorScope.bounds, display: retina), .nan),
            now: 10.05
        )
        #expect(dupBadTS.route == .recheckAXLocal)
        #expect(tDupNonFinite.invalidationReason == .windowMoved)

        // Safety control: captureResumed with non-finite `now` MUST NOT lift hold.
        var tHoldNonFinite = boundFresh()
        _ = tHoldNonFinite.ingestWindowEvent(ev(.captureHeld(reason: .captureHeld), 10.03), now: 10.03)
        let badResume = tHoldNonFinite.ingestWindowEvent(ev(.captureResumed(captureGeneration: 6), 10.1), now: .nan)
        #expect(badResume.route == .invalidateAndBlock(.captureHeld))
        #expect(tHoldNonFinite.isHeld)

        // Safety control: late move while stopped, held, or minimized stays blocked and never lifts hold/Stop.
        for blocking: ObservationWindowEvent.Kind in [.stopRequested, .captureHeld(reason: .captureHeld), .windowMinimized] {
            var tBlocked = boundFresh()
            _ = tBlocked.ingestWindowEvent(ev(blocking, 10.03), now: 10.03)
            _ = tBlocked.ingestWindowEvent(
                ev(.windowMoved(bounds: editorScope.bounds.offsetBy(dx: -40, dy: 0), display: nil), 9.8),
                now: 10.05
            )
            #expect(tBlocked.invalidationReason != nil)
            #expect(!tBlocked.freshness(now: 10.06).freshForRereadOnly)
            if case .captureHeld = blocking {
                let resume = tBlocked.ingestWindowEvent(ev(.captureResumed(captureGeneration: 6), 10.1), now: 10.1)
                #expect(resume.route == .invalidateAndBlock(.windowMoved))
                #expect(tBlocked.invalidationReason == .windowMoved)
            }
            if case .stopRequested = blocking {
                #expect(tBlocked.isRevoked)
                #expect(tBlocked.invalidationReason == .scopeRevoked)
            }
        }
    }

    @Test func configValidationFromInitAndJSONEnforcesFiniteBounds() throws {
        // Init bounds aligned with #299 (BoundedMotionPolicy) and WindowFrameCache.maxAge (1.5s).
        let huge = LocalObservationConfig(
            maxFrameAgeSeconds: 999.0,
            maxAXAgeSeconds: .infinity,
            maxCrossModalSkewSeconds: 50.0,
            maxOwnActionSuppressionSeconds: 120.0,
            visualSettleSeconds: 999.0,
            cellDeltaThreshold: 999,
            stabilityTolerance: 999,
            minPersistentCells: 0,
            largeSceneChangeFraction: 5.0,
            unexpectedRegionMinCells: 0,
            targetMoveThresholdPt: 500.0,
            blockMatchSearchRadiusCells: 99
        )
        #expect(huge.maxFrameAgeSeconds == 1.5)
        #expect(huge.maxAXAgeSeconds == 0.1)
        #expect(huge.maxCrossModalSkewSeconds == 0.75)
        #expect(huge.maxOwnActionSuppressionSeconds == 2.0)
        #expect(huge.visualSettleSeconds == 1.0)
        #expect(huge.cellDeltaThreshold == 20)
        #expect(huge.stabilityTolerance == 255)
        #expect(huge.minPersistentCells == 1)
        #expect(huge.largeSceneChangeFraction == 1.0)
        #expect(huge.unexpectedRegionMinCells == 2)
        #expect(huge.targetMoveThresholdPt == 2.0)
        #expect(huge.blockMatchSearchRadiusCells == 4)

        let capped = LocalObservationConfig(
            cellDeltaThreshold: .max, minPersistentCells: .max, unexpectedRegionMinCells: .max
        )
        #expect(capped == LocalObservationConfig())

        let nonFinite = LocalObservationConfig(
            maxFrameAgeSeconds: .nan,
            maxAXAgeSeconds: -1.0,
            maxCrossModalSkewSeconds: .infinity,
            maxOwnActionSuppressionSeconds: .nan,
            visualSettleSeconds: .nan,
            largeSceneChangeFraction: .nan,
            targetMoveThresholdPt: .infinity
        )
        #expect(nonFinite.maxFrameAgeSeconds == 0.1)
        #expect(nonFinite.maxAXAgeSeconds == 0.1)
        #expect(nonFinite.maxCrossModalSkewSeconds == 0.05)
        #expect(nonFinite.maxOwnActionSuppressionSeconds == 0.05)
        #expect(nonFinite.visualSettleSeconds == 0.35)
        #expect(nonFinite.largeSceneChangeFraction == 0.05)
        #expect(nonFinite.targetMoveThresholdPt == 0.5)

        // Valid config round-trips cleanly through JSON.
        let valid = LocalObservationConfig()
        let encoded = try JSONEncoder().encode(valid)
        let decoded = try JSONDecoder().decode(LocalObservationConfig.self, from: encoded)
        #expect(decoded == valid)

        // Out-of-bounds JSON payloads MUST throw DecodingError.
        let baseDict = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        let badOverrides: [(String, Any)] = [
            ("max_frame_age_seconds", 1.51),
            ("max_frame_age_seconds", 0.0),
            ("max_frame_age_seconds", -1.0),
            ("max_ax_age_seconds", 10.0),
            ("max_ax_age_seconds", 0.05),
            ("max_cross_modal_skew_seconds", 0.76),
            ("max_cross_modal_skew_seconds", 0.0),
            ("max_own_action_suppression_seconds", 2.01),
            ("max_own_action_suppression_seconds", 0.01),
            ("visual_settle_seconds", 1.01),
            ("visual_settle_seconds", 0.01),
            ("cell_delta_threshold", 0),
            ("cell_delta_threshold", 21),
            ("cell_delta_threshold", 255),
            ("stability_tolerance", -1),
            ("stability_tolerance", 256),
            ("min_persistent_cells", 0),
            ("min_persistent_cells", 5),
            ("min_persistent_cells", Int.max),
            ("large_scene_change_fraction", 0.01),
            ("large_scene_change_fraction", 1.5),
            ("unexpected_region_min_cells", 1),
            ("unexpected_region_min_cells", 13),
            ("target_move_threshold_pt", 0.1),
            ("target_move_threshold_pt", 2.0.nextUp),
            ("target_move_threshold_pt", 48.0),
            ("block_match_search_radius_cells", 0),
            ("block_match_search_radius_cells", 5)
        ]
        for (key, value) in badOverrides {
            var dict = baseDict
            dict[key] = value
            let data = try JSONSerialization.data(withJSONObject: dict)
            #expect(throws: DecodingError.self, "Expected JSON rejection for \(key)=\(value)") {
                _ = try JSONDecoder().decode(LocalObservationConfig.self, from: data)
            }
        }
    }

    @Test func pendingVisualChangePausesFreshnessImmediatelyAtTrackerBoundary() {
        var t = LocalObservationTracker(config: LocalObservationConfig(visualSettleSeconds: 0.35))
        t.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 5, layoutRevision: 2, now: 10.0)
        _ = t.ingestFrame(makeFrame(seq: 1, generation: 5, layoutRevision: 2, timestamp: 10.01, luma: flatGrid(30)), now: 10.01)
        _ = t.ingestAXSnapshot(
            LocalAXObservationSnapshot(
                scopeID: scopeID, captureGeneration: 5, layoutRevision: 2, timestamp: 10.02,
                scope: editorScope, elements: [AXElementSnapshot(ref: 1, role: "AXButton", label: "Apply", frame: [300, 240, 100, 80])]
            ),
            now: 10.02
        )
        #expect(t.freshness(now: 10.03).freshForRereadOnly)

        var dialogGrid = flatGrid(30)
        paintRect(in: &dialogGrid, cols: 10...13, rows: 10...13, luma: 240)
        let first = t.ingestFrame(makeFrame(seq: 2, generation: 5, layoutRevision: 2, timestamp: 10.1, luma: dialogGrid), now: 10.1)
        #expect(first.route == .ignoreLocal)

        // Immediately, mid-settle, clock-rollback, and non-finite `now` MUST pause freshness (fail closed).
        for probeNow in [10.05, 10.1, 10.2, 10.44, 10.5, .nan] {
            let f = t.freshness(now: probeNow)
            #expect(f.status == .invalidated)
            #expect(f.pairing == .unknown)
            #expect(!f.freshForRereadOnly)
        }
        // Tracker itself is NOT permanently invalidated so a revert frame still clears the pause.
        #expect(t.invalidationReason == nil)
        let reverted = t.ingestFrame(makeFrame(seq: 3, generation: 5, layoutRevision: 2, timestamp: 10.25, luma: flatGrid(30)), now: 10.25)
        #expect(reverted.route == .ignoreLocal)
        #expect(t.freshness(now: 10.26).freshForRereadOnly)

        // Re-trigger pending dialog and verify settle still escalates and requires fresh complete AX.
        _ = t.ingestFrame(makeFrame(seq: 4, generation: 5, layoutRevision: 2, timestamp: 10.3, luma: dialogGrid), now: 10.3)
        #expect(t.checkPendingVisualChange(now: 10.5) == nil)
        #expect(!t.freshness(now: 10.5).freshForRereadOnly)
        let settled = t.checkPendingVisualChange(now: 10.7)
        #expect(settled?.route == .escalateSemantic(reason: "unexpected_visual_region"))
        #expect(!t.freshness(now: 10.71).freshForRereadOnly)
    }

    @Test func measuresSyntheticLocalLatencySeparatelyFromDeviceClaims() throws {
        var tracker = LocalObservationTracker()
        tracker.bind(scopeID: scopeID, scope: editorScope, captureGeneration: 1, layoutRevision: 0, now: 1.0)
        let button = AXElementSnapshot(ref: 1, role: "AXButton", label: "Apply", frame: [300, 240, 100, 80])
        _ = tracker.trackTarget(id: "apply", element: button, timestamp: 1.0)

        var frameA = flatGrid(35)
        paintRect(in: &frameA, cols: 4...5, rows: 4...5, luma: 215)
        var frameB = flatGrid(35)
        paintRect(in: &frameB, cols: 5...6, rows: 4...5, luma: 215)

        var seq: UInt32 = 1
        var ts = 1.0
        _ = tracker.ingestFrame(makeFrame(seq: seq, generation: 1, layoutRevision: 0, timestamp: ts, luma: frameA), now: ts)

        let report = SyntheticLatencyReport.measure(operation: "local_frame_diff_and_block_shift", iterations: 200) {
            seq &+= 1
            ts += 0.01
            let grid = seq.isMultiple(of: 2) ? frameB : frameA
            _ = tracker.ingestFrame(makeFrame(seq: seq, generation: 1, layoutRevision: 0, timestamp: ts, luma: grid), now: ts)
        }
        #expect(report.provenance == .syntheticOfflineNotDeviceClaim)
        let p50 = try #require(report.p50Ms)
        let p95 = try #require(report.p95Ms)
        #expect(p95 < 10.0)

        let encoded = try JSONEncoder().encode(tracker.freshness(now: ts))
        let decoded = try JSONDecoder().decode(ObservationFreshnessState.self, from: encoded)
        #expect(decoded == tracker.freshness(now: ts))

        print("Synthetic offline only (not device claim) · \(report.operation) n=\(report.iterations): p50=\(p50)ms p95=\(p95)ms p99=\(report.p99Ms ?? -1)ms max=\(report.maxMs ?? -1)ms")
    }
}
