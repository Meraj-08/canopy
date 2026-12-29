import CoreMedia
import Foundation

/// Read-only local evidence for one authorized stream. No JPEG, AX handles or
/// authority leave this owner. Cache and wire timestamps remain wall time.
@MainActor
final class LocalWindowObservation {
    nonisolated static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    private var tracker = LocalObservationTracker()
    private var policy: AdaptiveFrameSelectionPolicy?
    private var policyConsent: UInt64?
    private var lastDecision: LocalObservationDecision?
    private var lastReportedTargetMovement: TargetMovementState = .untracked
    private var deliveredUnsettled: (generation: UInt64, revision: UInt64, sequence: UInt32)?
    private var lastResetReason: CaptureInvalidationReason?
    private var source: (generation: UInt64, revision: UInt64, started: Double)?
    private var published: (sequence: UInt32, time: Double)?
    private var pendingRead: (id: UUID, started: Double, consent: UInt64)?
    private var paired = false
    private var settledAt: Double?
    private var cutoff = -Double.infinity

    /// Record the native source boundary before capture starts. The AX scope
    /// ID arrives later, but its frame must come from this exact source.
    func attach(generation: UInt64, revision: UInt64) {
        if let scope = tracker.boundScope {
            let now = Self.now
            tracker.ingestWindowEvent(.init(kind: .captureHeld(reason: .captureHeld), timestamp: now,
                                            sourcePID: scope.pid, sourceWindowID: scope.windowID), now: now)
        }
        discardEvidence(through: Self.now)
        source = (generation, revision, cutoff)
    }

    func missedEvents(at stamp: Double) {
        let now = Self.now
        if let scope = tracker.boundScope {
            tracker.ingestWindowEvent(.init(kind: .eventsCoalescedOrMissed, timestamp: stamp,
                                            sourcePID: scope.pid, sourceWindowID: scope.windowID), now: now)
        }
        stopPolicy()
        // A sample captured before delivery may still be in the encoder.
        cutoff = now
        published = nil
        settledAt = nil
        pendingRead = nil
        lastDecision = nil
        lastReportedTargetMovement = .untracked
        deliveredUnsettled = nil
        paired = false
    }

    func reset(_ kind: ObservationWindowEvent.Kind) {
        if let scope = tracker.boundScope {
            let now = Self.now
            tracker.ingestWindowEvent(.init(kind: kind, timestamp: now, sourcePID: scope.pid,
                                            sourceWindowID: scope.windowID), now: now)
        }
        switch kind {
        case .stopRequested, .consentRevoked:
            lastResetReason = .scopeRevoked
        case .secureContentDetected:
            lastResetReason = .secureControlDetected
        case .captureHeld(let reason):
            if lastResetReason != .scopeRevoked && lastResetReason != .secureControlDetected {
                lastResetReason = reason
            }
        default:
            break
        }
        discardEvidence(through: Self.now)
    }

    func discardPublication(sequence: UInt32, expiredReadStarted: Double?) -> Bool {
        guard let current = published else { return false }
        if current.sequence == sequence {
            discardEvidence(through: current.time)
            return true
        }
        // The expired AX read may have yielded while its successor was encoded.
        // Keep only the new publication. It still needs its own complete AX scan.
        guard let expiredReadStarted, current.sequence > sequence, current.time > expiredReadStarted,
              pendingRead == nil, !paired, lastResetReason == nil else { return false }
        discardEvidence(through: current.time)
        published = current
        return true
    }

    /// A watch can be retired while a scan is running. Use its retirement time
    /// so a newer capture already in the encoder remains eligible.
    func discardEvidence(through stamp: Double) {
        guard stamp.isFinite, stamp > cutoff || (stamp == cutoff && published != nil) else { return }
        stopPolicy()
        tracker = LocalObservationTracker()
        cutoff = stamp
        published = nil
        settledAt = nil
        pendingRead = nil
        lastDecision = nil
        lastReportedTargetMovement = .untracked
        deliveredUnsettled = nil
        paired = false
    }

    private func consumeTargetChanged() -> Bool {
        let current = tracker.lastTargetMovement
        defer { lastReportedTargetMovement = current }
        guard current != lastReportedTargetMovement else { return false }
        switch current {
        case .movedWithinWindow, .resized, .windowShifted, .disappeared, .outsideWindow, .ambiguousOrReplaced, .occludedByDialog:
            return true
        case .untracked, .stationary, .unknownReread, .protectedContent:
            return false
        }
    }

    func trackTarget(id: String, element: AXElementSnapshot, timestamp: Double) -> TargetMovementState {
        let state = tracker.trackTarget(id: id, element: element, timestamp: timestamp)
        lastReportedTargetMovement = state
        return state
    }

    func clearTarget() {
        tracker.clearTrackedTarget()
        lastReportedTargetMovement = .untracked
    }

    private func stopPolicy() {
        policy?.stop()
        policy = nil
        policyConsent = nil
    }

    private func currentFrameIdentity(for frame: CapturedObservationFrame, time: Double,
                                      revision: UInt64) -> NativeObservationIdentity? {
        guard let scopeID = tracker.boundScopeID, frame.scope.windowID != 0 else { return nil }
        return NativeObservationIdentity(
            scopeID: scopeID,
            windowID: frame.scope.windowID,
            captureGeneration: frame.captureGeneration,
            layoutRevision: revision,
            frameSeq: frame.seq,
            timestamp: time
        )
    }

    /// Forward confirmed tracker classifications (even when invalidated) and fresh
    /// classifications to `312`'s policy without consuming an unselected frame.
    /// Skip unpaired/unconfirmed publications so a post-cutoff recovery frame is
    /// not consumed before its AX read arrives.
    private func recordDecision(_ decision: LocalObservationDecision, consent: UInt64,
                                consentIsCurrent: Bool, privacyAllowed: Bool, now: Double,
                                alwaysForward: Bool = false) {
        lastDecision = decision
        guard let policy, let identity = decision.freshness.frameIdentity,
              identity.frameSeq != nil else { return }
        let change = decision.visualChange?.kind ?? .unchanged
        let isConfirmed: Bool
        switch change {
        case .localControlChange, .targetVisualShift, .unexpectedOverlayOrRegion, .largeSceneChange:
            // Both a second picture and a timed confirmation advance the
            // tracker's evidence floor while another picture may be encoding.
            settledAt = now
            isConfirmed = true
        case .unchanged, .transientAnimation:
            isConfirmed = false
        }
        guard alwaysForward || isConfirmed || decision.freshness.status == .fresh else { return }
        _ = policy.evaluate(
            frame: identity,
            freshness: decision.freshness.status,
            change: change,
            targetChanged: consumeTargetChanged(),
            backpressured: true,
            consentRevision: consent,
            consentIsCurrent: consentIsCurrent,
            privacyAllowed: privacyAllowed,
            now: now
        )
    }

    func publish(_ frame: CapturedObservationFrame, time: Double, revision: UInt64,
                 consent: UInt64 = 0, consentIsCurrent: Bool = true, privacyAllowed: Bool = true) {
        let now = Self.now
        paired = false
        pendingRead = nil
        guard let source, frame.captureGeneration == source.generation, revision == source.revision,
              time.isFinite, time > cutoff, time <= now,
              frame.sample.count == 256 else {
            published = nil
            return
        }
        // Reject repeated and regressing samples even after a rejected publication.
        cutoff = time
        published = (frame.seq, time)
        // The first AX scan supplies the native surface ID. Subsequent stream
        // publications can update visual change tracking without another scan.
        if let id = tracker.boundScopeID {
            let decision = ingest(frame, time: time, revision: revision, id: id, now: now)
            recordDecision(decision, consent: consent, consentIsCurrent: consentIsCurrent,
                           privacyAllowed: privacyAllowed, now: now)
        }
    }

    @discardableResult
    private func ingest(_ frame: CapturedObservationFrame, time: Double, revision: UInt64,
                        id: UUID, now: Double) -> LocalObservationDecision {
        tracker.ingestFrame(.init(scopeID: id, sequence: frame.seq, captureGeneration: frame.captureGeneration,
                                  layoutRevision: revision, timestamp: time, scope: frame.scope,
                                  gridWidth: 16, gridHeight: 16, luma: frame.sample), now: now)
    }

    /// A frame already in the encoder when the tracker advanced its floor
    /// cannot be repaired by scanning AX again. Request one newer publication.
    func takePreSettleRecovery(sequence: UInt32, consent: UInt64) -> Bool {
        guard let settledAt, let published, published.sequence == sequence,
              published.time <= settledAt, let prior = tracker.lastFrameIdentity?.frameSeq,
              prior < sequence, !paired, pendingRead == nil, lastResetReason == nil,
              policyConsent == consent else { return false }
        self.settledAt = nil
        return true
    }

    func beginRead(consent: UInt64, consentIsCurrent: Bool = true, privacyAllowed: Bool = true) -> UUID {
        paired = false
        let now = Self.now
        if let settled = tracker.checkPendingVisualChange(now: now) {
            recordDecision(settled, consent: consent, consentIsCurrent: consentIsCurrent,
                           privacyAllowed: privacyAllowed, now: now, alwaysForward: true)
        }
        let id = UUID()
        pendingRead = (id, now, consent)
        return id
    }

    func discardRead(_ read: UUID) {
        if pendingRead?.id == read { pendingRead = nil }
    }

    func finishRead(_ ax: DesktopObservation, read: UUID, frame: CapturedObservationFrame,
                    revision: UInt64, consent: UInt64, consentIsCurrent: Bool = true,
                    privacyAllowed: Bool = true) {
        guard let pending = pendingRead, pending.id == read else { return }
        pendingRead = nil
        // Cancellation belongs to this scan, never to its successor.
        guard !Task.isCancelled, pending.consent == consent else {
            reset(.consentRevoked)
            return
        }
        let started = pending.started
        guard !WindowCaptureScope.containsSecureControl(in: ax.elements) else {
            reset(.secureContentDetected(detail: "AX"))
            return
        }
        guard let source, frame.captureGeneration == source.generation, revision == source.revision,
              let published, published.sequence == frame.seq,
              published.time <= started, ax.bundleID == frame.scope.bundle,
              ax.scanStatus == "complete" else { return }
        let now = Self.now
        let rebound = tracker.boundScopeID != ax.scopeID
        if rebound {
            stopPolicy()
            lastReportedTargetMovement = .untracked
            deliveredUnsettled = nil
            settledAt = nil
            tracker = LocalObservationTracker()
            tracker.bind(scopeID: ax.scopeID, scope: frame.scope, captureGeneration: frame.captureGeneration,
                         layoutRevision: revision, now: source.started)
            let frameDecision = ingest(frame, time: published.time, revision: revision, id: ax.scopeID, now: now)
            lastDecision = frameDecision
        }
        guard tracker.lastFrameIdentity?.frameSeq == frame.seq else { return }
        let axDecision = tracker.ingestAXSnapshot(.init(scopeID: ax.scopeID, captureGeneration: frame.captureGeneration,
                                                        layoutRevision: revision, timestamp: started, scope: frame.scope,
                                                        elements: ax.elements, scanStatus: ax.scanStatus), now: now)
        paired = tracker.lastAXIdentity?.timestamp == started
        if paired {
            lastResetReason = nil
        }
        if paired, (policy == nil || policyConsent != consent || rebound) {
            stopPolicy()
            let binding = NativeObservationIdentity(
                scopeID: ax.scopeID,
                windowID: frame.scope.windowID,
                captureGeneration: frame.captureGeneration,
                layoutRevision: revision,
                frameSeq: nil,
                timestamp: source.started
            )
            policy = AdaptiveFrameSelectionPolicy(binding: binding, consentRevision: consent)
            policyConsent = consent
            if let change = lastDecision?.visualChange?.kind, change != .unchanged,
               axDecision.freshness.status != .fresh {
                recordDecision(axDecision, consent: consent, consentIsCurrent: consentIsCurrent,
                               privacyAllowed: privacyAllowed, now: now)
            }
        }
    }

    /// Only the exact publication that confirmed a visual change can be
    /// shown for post-action verification while below the reread floor.
    func confirmedChange(sequence: UInt32) -> Bool {
        guard paired, published?.sequence == sequence, lastResetReason == nil,
              let decision = lastDecision, decision.freshness.frameIdentity?.frameSeq == sequence,
              let change = decision.visualChange?.kind else { return false }
        switch change {
        case .localControlChange, .targetVisualShift, .unexpectedOverlayOrRegion, .largeSceneChange:
            return true
        case .unchanged, .transientAnimation:
            return false
        }
    }

    func retirePendingComparison(sequence: UInt32) -> Bool {
        // The picture can change again while the advisory command is in flight.
        // Retire only the current publication's pending comparison on this stream.
        guard let current = published?.sequence, current >= sequence,
              pendingRead == nil, lastResetReason == nil,
              lastDecision?.freshness.frameIdentity?.frameSeq == current,
              lastDecision?.visualChange?.kind == .transientAnimation,
              tracker.freshness(now: Self.now).invalidationReason == .staleGeneration else { return false }
        discardEvidence(through: Self.now)
        return true
    }

    func isFresh(sequence: UInt32) -> Bool {
        guard paired, published?.sequence == sequence else { return false }
        let state = tracker.freshness(now: Self.now)
        return state.pairing == .paired && state.freshForRereadOnly
    }

    /// Ask `312`'s `AdaptiveFrameSelectionPolicy` whether the current paired frame
    /// should be selected now. Never creates authority, captures, or network traffic.
    func selectFrame(
        _ frame: CapturedObservationFrame,
        backpressured: Bool,
        consentRevision: UInt64,
        consentIsCurrent: Bool,
        privacyAllowed: Bool
    ) -> NativeObservationIdentity? {
        let now = Self.now
        if !consentIsCurrent || !privacyAllowed {
            reset(.consentRevoked)
            return nil
        }
        if let settled = tracker.checkPendingVisualChange(now: now) {
            recordDecision(settled, consent: consentRevision, consentIsCurrent: consentIsCurrent,
                           privacyAllowed: privacyAllowed, now: now, alwaysForward: true)
        }
        guard paired, let source, frame.captureGeneration == source.generation,
              let published, published.sequence == frame.seq,
              let policy, policyConsent == consentRevision,
              let identity = currentFrameIdentity(for: frame, time: published.time, revision: source.revision) else {
            return nil
        }
        let state = tracker.freshness(now: now)
        let change: VisualChangeKind
        if let lastDecision, lastDecision.freshness.frameIdentity?.frameSeq == frame.seq {
            change = lastDecision.visualChange?.kind ?? .unchanged
        } else {
            change = .unchanged
        }
        return policy.evaluate(
            frame: identity,
            freshness: state.status,
            change: change,
            targetChanged: consumeTargetChanged(),
            backpressured: backpressured,
            consentRevision: consentRevision,
            consentIsCurrent: consentIsCurrent,
            privacyAllowed: privacyAllowed,
            now: now
        )
    }

    /// Permits one delivery of a genuinely fresh, AX-checked single-frame
    /// change that is only awaiting `visualSettleSeconds` confirmation.
    /// Never promotes stale, expired, superseded, settled/pre-cutoff, skewed,
    /// unpaired, or duplicate evidence.
    func allowFreshUnsettledSingleFrame(
        _ frame: CapturedObservationFrame,
        revision: UInt64,
        consentRevision: UInt64,
        consentIsCurrent: Bool,
        privacyAllowed: Bool
    ) -> Bool {
        let now = Self.now
        guard consentIsCurrent, privacyAllowed else {
            reset(.consentRevoked)
            return false
        }
        if let settled = tracker.checkPendingVisualChange(now: now) {
            recordDecision(settled, consent: consentRevision, consentIsCurrent: consentIsCurrent,
                           privacyAllowed: privacyAllowed, now: now, alwaysForward: true)
            return false
        }
        guard paired,
              let source, frame.captureGeneration == source.generation, revision == source.revision,
              let published, published.sequence == frame.seq,
              let lastDecision,
              lastDecision.freshness.frameIdentity?.frameSeq == frame.seq,
              lastDecision.visualChange?.kind == .transientAnimation else {
            return false
        }
        let key = (frame.captureGeneration, revision, frame.seq)
        guard deliveredUnsettled.map({ $0 != key }) ?? true else { return false }
        let state = tracker.freshness(now: now)
        guard state.status == .invalidated,
              state.invalidationReason == .staleGeneration,
              let frameID = state.frameIdentity, frameID.frameSeq == frame.seq,
              let axID = state.axIdentity,
              frameID.pairsWith(axID),
              let frameAge = state.frameAgeSeconds, frameAge.isFinite, frameAge >= 0,
              frameAge <= LocalObservationConfig.maxAllowedFrameAgeSeconds,
              let axAge = state.axAgeSeconds, axAge.isFinite, axAge >= 0,
              axAge <= LocalObservationConfig.maxAllowedAXAgeSeconds,
              let skew = state.crossModalSkewSeconds, skew.isFinite,
              skew <= LocalObservationConfig.maxAllowedCrossModalSkewSeconds else {
            return false
        }
        return true
    }

    /// Records that an unsettled single-frame change was ACKed/bound by the peer.
    func markUnsettledDelivered(_ frame: CapturedObservationFrame, revision: UInt64) {
        deliveredUnsettled = (frame.captureGeneration, revision, frame.seq)
    }

    /// Exposes the tracker's latest freshness state for tests and diagnostics without mutating policy.
    func currentFreshness() -> ObservationFreshnessState {
        let state = tracker.freshness(now: Self.now)
        if let reason = lastResetReason, state.invalidationReason == nil {
            return ObservationFreshnessState(
                status: .invalidated,
                pairing: .unknown,
                invalidationReason: reason,
                scopeID: state.scopeID,
                windowID: state.windowID,
                captureGeneration: state.captureGeneration,
                layoutRevision: state.layoutRevision,
                frameIdentity: state.frameIdentity,
                axIdentity: state.axIdentity,
                frameAgeSeconds: state.frameAgeSeconds,
                axAgeSeconds: state.axAgeSeconds,
                crossModalSkewSeconds: state.crossModalSkewSeconds,
                requiresNativePrecommitCheck: true,
                freshForRereadOnly: false
            )
        }
        return state
    }
}
