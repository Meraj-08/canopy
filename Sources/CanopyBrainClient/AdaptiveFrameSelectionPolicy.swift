/// Synchronous local advice for one observation binding. The caller supplies the
/// tracker's classification and current checks on every evaluation, including
/// when pressure clears. A returned identity grants no permission to act or send.
public final class AdaptiveFrameSelectionPolicy {
    private let binding: NativeObservationIdentity
    private let consentRevision: UInt64
    private let maxAge = LocalObservationConfig().maxFrameAgeSeconds
    private var stopped = false
    private var latest: NativeObservationIdentity?
    private var lastCheck: Double?
    private var lastSelection: Double?
    private var consumedLatest = false
    private var deferredChange: Double?

    /// Only the scope, window, capture generation and layout pin this instance.
    public init(binding: NativeObservationIdentity, consentRevision: UInt64) {
        self.binding = binding
        self.consentRevision = consentRevision
    }

    /// Terminal even if consent is subsequently restored.
    public func stop() {
        stopped = true
        deferredChange = nil
        latest = nil
    }

    // Forget the old picture when a confirmed change cannot be used.
    // Only a fresh input can establish the replacement baseline.
    private func discardPending() {
        if deferredChange != nil { lastSelection = nil }
        deferredChange = nil
    }

    /// Times are seconds on the frame's clock. Pass targetChanged on a target
    /// transition, not continuously while a tracked target remains displaced.
    public func evaluate(
        frame: NativeObservationIdentity,
        freshness: ObservationFreshnessState.Status,
        change: VisualChangeKind,
        targetChanged: Bool,
        backpressured: Bool,
        consentRevision: UInt64,
        consentIsCurrent: Bool,
        privacyAllowed: Bool,
        now: Double
    ) -> NativeObservationIdentity? {
        guard !stopped, consentIsCurrent, privacyAllowed,
              consentRevision == self.consentRevision,
              frame.scopeID == binding.scopeID, frame.windowID == binding.windowID else {
            stop()
            return nil
        }
        // A delayed callback from a retired source says nothing about the
        // current layout. Consent and scope loss still take precedence.
        guard frame.captureGeneration >= binding.captureGeneration else { return nil }
        guard binding.pairsWith(frame) else {
            stop()
            return nil
        }
        guard now.isFinite, now >= (lastCheck ?? now),
              frame.timestamp.isFinite, frame.timestamp >= 0,
              frame.timestamp <= now,
              let sequence = frame.frameSeq, sequence > 0 else {
            discardPending()
            return nil
        }
        lastCheck = now
        if let latest, frame != latest {
            // Multiple frames can share a clock tick. Use forward sequence
            // distance on the stream's nonzero UInt32 ring, including wrap.
            let prior = latest.frameSeq ?? 0
            let distance = sequence >= prior ? sequence - prior : (UInt32.max - prior) + sequence
            guard distance > 0, distance <= UInt32.max / 2, frame.timestamp >= latest.timestamp else {
                discardPending()
                return nil
            }
        }
        if frame != latest {
            latest = frame
            consumedLatest = false
        }
        let confirmed: Bool
        switch change {
        case .localControlChange, .targetVisualShift, .unexpectedOverlayOrRegion, .largeSceneChange:
            confirmed = true
        case .unchanged, .transientAnimation:
            confirmed = targetChanged
        }
        guard freshness == .fresh, now - frame.timestamp <= maxAge else {
            discardPending()
            // A freshness interruption alone does not change the picture.
            // Only confirmed or previously deferred changes need a new baseline.
            if confirmed { lastSelection = nil }
            consumedLatest = true
            return nil
        }
        // A settled tracker report can promote the same unselected sequence.
        guard !consumedLatest else { return nil }
        if let deferredChange, now - deferredChange > maxAge {
            discardPending()
        }
        if confirmed { deferredChange = frame.timestamp }
        guard !backpressured else { return nil }

        // Establish a baseline once. Static scenes need no refresh. Sample
        // sustained animation at most once per second, but never delay a
        // confirmed transition. Under pressure only the newest frame can win.
        if let lastSelection, deferredChange == nil {
            guard change == .transientAnimation, now - lastSelection >= 1 else { return nil }
        }
        consumedLatest = true
        lastSelection = now
        deferredChange = nil
        return frame
    }
}
