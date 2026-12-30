import Foundation

/// Read-only local motion surface on `WindowFrameStream` for authorized on-device consumers
/// (including W13.4 continuous steering and reacquisition).
///
/// Invariants:
/// - Never creates captures, transfers frames externally, or grants dispatch authority.
/// - All emitted `LocalMotionSignal` values carry `authorizesWrite == false` and are fenced
///   to the active generation, layout revision, and consent revision.
extension WindowFrameStream {
    /// Latest local motion signal from the connected source, if any.
    ///
    /// Passes the same check as queued signals. A reading that is no longer current, or whose
    /// consent is gone, comes back as `.invalidated` without any motion rather than as nil:
    /// a caller treats nil as "nothing against moving", so nil would lift a veto.
    package var latestLocalMotionSignal: LocalMotionSignal? {
        localMotionReading().signal
    }

    /// Consent may block on AX while capture continues. Read the cache afterwards,
    /// even for a first sample, and never repeat the consent walk on an empty cache.
    func localMotionReading(movement: (binding: VisualFrameBinding, goal: CGPoint, requireAppearance: Bool)? = nil,
                            exactRevision: Bool = false)
        -> (valid: Bool, signal: LocalMotionSignal?, targetMotion: Bool) {
        guard !isStreamClosed, let cache = activeMotionCache else { return (false, nil, false) }
        let consented = consentIsCurrent
        guard cache === activeMotionCache else { return (false, nil, false) }
        let latest: LocalMotionSignal?
        let targetMotion: Bool
        if let movement {
            let snapshot = cache.matchingSnapshot(movement.binding, now: Date().timeIntervalSince1970,
                                                  exactRevision: exactRevision, goal: movement.goal,
                                                  requireAppearance: movement.requireAppearance)
            guard snapshot.matches || snapshot.targetMotion else { return (false, nil, false) }
            targetMotion = snapshot.targetMotion
            latest = snapshot.signal
        } else {
            targetMotion = false
            latest = cache.latestMotionSignal
        }
        guard let signal = latest else { return (consented && !targetMotion, nil, false) }
        let current = consented && matchesMotionSource(signal, now: Date().timeIntervalSince1970)
        return (consented && !targetMotion, current ? signal : signal.withdrawn(), current && targetMotion)
    }

    /// Cumulative local motion processing metrics for the currently active stream lifetime.
    package var localMotionMetrics: LocalMotionMetrics? {
        activeMotionCache?.motionMetrics
    }

    /// Subscribes to read-only local motion signals emitted directly at the authorized frame source.
    /// Bounded (`bufferingNewest(8)`) so slow consumers never create backpressure on frame capture.
    ///
    /// Each value is checked again when it is read: one queued before a pause, close, layout
    /// change or loss of consent is dropped. A caller that suspends after receiving a value
    /// must call `isCurrentLocalMotion` again before relying on it.
    package func localMotionUpdates() -> AsyncStream<LocalMotionSignal> {
        let queued = queuedLocalMotion()
        return AsyncStream(unfolding: { [weak self] in
            for await signal in queued {
                if await self?.isCurrentLocalMotion(signal) == true { return signal }
            }
            return nil
        })
    }

    /// Whether a signal still describes the source that is authorized and connected now.
    /// Every pause, close and layout change advances the generation. The window, its permission
    /// and consent are looked up again too, since the capture can outlive them for a moment.
    package func isCurrentLocalMotion(
        _ signal: LocalMotionSignal,
        now: Double = Date().timeIntervalSince1970
    ) -> Bool {
        matchesMotionSource(signal, now: now) && consentIsCurrent
    }

    private func matchesMotionSource(_ signal: LocalMotionSignal, now: Double) -> Bool {
        guard !isStreamClosed, isStreaming,
              signal.kind != .invalidated,
              signal.captureGeneration == currentGeneration,
              signal.layoutRevision == currentLayoutRevision,
              signal.windowID == currentScope?.windowID,
              signal.timestamp <= now, now - signal.timestamp <= WindowFrameCache.maxAge else { return false }
        return true
    }

    private func queuedLocalMotion() -> AsyncStream<LocalMotionSignal> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(8)) { continuation in
            if isStreamClosed {
                continuation.finish()
                return
            }
            motionContinuations[id] = continuation
            continuation.onTermination = { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.motionContinuations.removeValue(forKey: id)
                }
            }
        }
    }

    /// One task per connected source. It ends when the source stops.
    func deliverMotion(_ signals: AsyncStream<LocalMotionSignal>, from cache: WindowFrameCache) {
        let generation = cache.generation
        let layout = cache.layoutRevision
        let consent = consentRevision
        motionDelivery?.cancel()
        motionDelivery = Task { [weak self] in
            for await signal in signals {
                guard !Task.isCancelled else { return }
                self?.emitLocalMotion(signal, expectedGeneration: generation,
                                      expectedConsent: consent, expectedLayout: layout)
            }
        }
    }

    func emitLocalMotion(
        _ signal: LocalMotionSignal,
        expectedGeneration: UInt64,
        expectedConsent: UInt64,
        expectedLayout: UInt64
    ) {
        guard !isStreamClosed,
              expectedGeneration == currentGeneration,
              expectedConsent == consentRevision,
              expectedLayout == currentLayoutRevision,
              !motionContinuations.isEmpty else { return }
        for continuation in motionContinuations.values {
            continuation.yield(signal)
        }
    }

    func finishMotionSubscribers() {
        for continuation in motionContinuations.values {
            continuation.finish()
        }
        motionContinuations.removeAll()
    }
}
