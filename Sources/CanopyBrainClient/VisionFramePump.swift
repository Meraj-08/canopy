import Foundation

/// Sends later pictures of the observation the Brain is already working on.
///
/// `WindowFrameStream.observationUpdates()` says when to look again. The pump always sends the
/// newest picture, one at a time, and never queues any. The Mac binds a picture only after the
/// Brain accepts it, so both sides agree on which one the next action was decided from.
@MainActor
package final class VisionFramePump {
    package enum Candidate {
        /// Nothing new, or a review is open. Look again after the next change.
        case unchanged
        case frame(CapturedObservationFrame)
        /// The picture expired while it was being checked. A still window sends no other update.
        case expired
        /// The window changed in a way this observation cannot describe.
        case needsObservation
    }

    package struct Source {
        let candidate: @MainActor () async -> Candidate
        let send: @MainActor (CapturedObservationFrame) async throws -> Void
        let bind: @MainActor (CapturedObservationFrame) -> Bool
        let retryRefused: @MainActor () -> Void
        let observeAgain: @MainActor () async -> Void

        package init(candidate: @escaping @MainActor () async -> Candidate,
                     send: @escaping @MainActor (CapturedObservationFrame) async throws -> Void,
                     bind: @escaping @MainActor (CapturedObservationFrame) -> Bool,
                     retryRefused: @escaping @MainActor () -> Void = {},
                     observeAgain: @escaping @MainActor () async -> Void) {
            self.candidate = candidate
            self.send = send
            self.bind = bind
            self.retryRefused = retryRefused
            self.observeAgain = observeAgain
        }
    }

    package struct Cadence: Sendable, Equatable {
        package let minInterval: Duration
        package let baseInterval: Duration
        package let maxInterval: Duration
        package let actionBoostWindow: Duration
        package let backoffFactor: Double
        package let idleFactor: Double

        package init(
            minInterval: Duration = .milliseconds(500),
            baseInterval: Duration = .seconds(1),
            maxInterval: Duration = .seconds(4),
            actionBoostWindow: Duration = .seconds(2),
            backoffFactor: Double = 1.5,
            idleFactor: Double = 1.5
        ) {
            let safeMin = max(.zero, minInterval)
            let safeBase = max(safeMin, baseInterval)
            let safeMax = max(safeBase, maxInterval)
            self.minInterval = safeMin
            self.baseInterval = safeBase
            self.maxInterval = safeMax
            self.actionBoostWindow = max(.zero, actionBoostWindow)
            self.backoffFactor = max(1.0, backoffFactor)
            self.idleFactor = max(1.0, idleFactor)
        }

        package static let adaptive = Cadence()

        package static func fixed(_ interval: Duration) -> Cadence {
            Cadence(minInterval: interval, baseInterval: interval, maxInterval: interval,
                    actionBoostWindow: .zero, backoffFactor: 1.0, idleFactor: 1.0)
        }
    }

    private enum Outcome { case bound, unchanged, retry, failed }

    /// The Brain refuses pictures less than half a second apart.
    package static let interval = Duration.seconds(1)
    package static let replyLimit = Duration.seconds(3)
    static let maxAttempts = 4
    /// Refusals that a later picture can get past.
    static let retryable: Set<String> = ["rate_limited", "stale_frame", "action_pending"]

    private let source: Source
    private let cadence: Cadence
    private let replyLimit: Duration
    private var task: Task<Void, Never>?
    private var pending: CapturedObservationFrame?
    private var outcome: Outcome?
    private var waiter: CheckedContinuation<Void, Never>?
    private var nextSend = ContinuousClock.now
    private var actionBoostUntil: ContinuousClock.Instant?
    package private(set) var currentInterval: Duration
    package private(set) var isActive = false
    package private(set) var sentCount = 0
    package private(set) var acceptedCount = 0
    package private(set) var droppedCount = 0
    package private(set) var unchangedCount = 0
    package private(set) var backpressureCount = 0
    package private(set) var actionBoostCount = 0

    package init(source: Source, interval: Duration = VisionFramePump.interval,
                 replyLimit: Duration = VisionFramePump.replyLimit) {
        self.source = source
        self.cadence = .fixed(interval)
        self.currentInterval = interval
        self.replyLimit = replyLimit
    }

    package init(source: Source, cadence: Cadence,
                 replyLimit: Duration = VisionFramePump.replyLimit) {
        self.source = source
        self.cadence = cadence
        self.currentInterval = cadence.baseInterval
        self.replyLimit = replyLimit
    }

    /// Briefly restores the fast cadence floor after a desktop action so the first visual change is sent promptly.
    package func noteActionCompleted(now: ContinuousClock.Instant = .now) {
        guard isActive else { return }
        actionBoostCount += 1
        unchangedCount = 0
        backpressureCount = 0
        actionBoostUntil = now + cadence.actionBoostWindow
        currentInterval = cadence.minInterval
        let soonest = now + cadence.minInterval
        if nextSend > soonest { nextSend = soonest }
    }

    private func scaled(_ duration: Duration, by factor: Double) -> Duration {
        let components = duration.components
        let seconds = Double(components.seconds) + Double(components.attoseconds) / 1e18
        let next = seconds * factor
        let clampedMin = Double(cadence.minInterval.components.seconds) + Double(cadence.minInterval.components.attoseconds) / 1e18
        let clampedMax = Double(cadence.maxInterval.components.seconds) + Double(cadence.maxInterval.components.attoseconds) / 1e18
        let bounded = min(clampedMax, max(clampedMin, next))
        return .nanoseconds(Int64((bounded * 1e9).rounded()))
    }

    private func isActionBoosted(now: ContinuousClock.Instant = .now) -> Bool {
        guard let actionBoostUntil else { return false }
        return now < actionBoostUntil
    }

    private func backOffIfIdle() {
        // A queued wakeup can describe the frame we just bound. Keep the
        // action boost through idle samples without undoing real backpressure.
        guard !isActionBoosted() else { return }
        currentInterval = scaled(currentInterval, by: cadence.idleFactor)
    }

    package func start(_ updates: AsyncStream<ObservationWakeup>) {
        guard task == nil, !isActive else { return }
        isActive = true
        currentInterval = cadence.baseInterval
        actionBoostUntil = nil
        // The first picture went out with the observation itself.
        nextSend = .now + currentInterval
        task = Task { [weak self] in
            // The window may have changed before this subscription existed.
            guard await self?.offer() == true else { return }
            for await update in updates {
                // A moved or lost window belongs to the observation watch.
                guard !Task.isCancelled else { return }
                switch update {
                case .freshSnapshot, .checkStill: break
                case .layoutRecovered, .invalidated:
                    self?.stop()
                    return
                }
                guard await self?.offer() == true else { return }
            }
            self?.stop()
        }
    }

    /// Ends delivery at once. A reply that arrives later binds nothing.
    package func stop() {
        isActive = false
        task?.cancel()
        task = nil
        pending = nil
        actionBoostUntil = nil
        currentInterval = cadence.baseInterval
        settle(.failed)
    }

    /// Runs on the ordered event loop, so the picture is bound before any action
    /// decided from it can arrive.
    package func receive(seq: UInt32, accepted: Bool, reason: String?) {
        guard isActive, let frame = pending, frame.seq == seq, outcome == nil else { return }
        if accepted {
            let bound = source.bind(frame)
            if bound { acceptedCount += 1 }
            settle(bound ? .bound : .failed)
        } else if reason == "unchanged_frame" {
            unchangedCount += 1
            droppedCount += 1
            settle(.unchanged)
        } else {
            droppedCount += 1
            let isRetry = reason.map(Self.retryable.contains) == true
            if isRetry {
                backpressureCount += 1
                source.retryRefused()
            }
            settle(isRetry ? .retry : .failed)
        }
    }

    private func settle(_ result: Outcome) {
        if outcome == nil { outcome = result }
        waiter?.resume()
        waiter = nil
    }

    /// Returns false once the pump has ended.
    private func offer() async -> Bool {
        for _ in 0..<Self.maxAttempts {
            if ContinuousClock.now < nextSend { try? await Task.sleep(until: nextSend, clock: .continuous) }
            guard isActive, !Task.isCancelled else { return false }
            let candidate = await source.candidate()
            guard isActive, !Task.isCancelled else { return false }
            switch candidate {
            case .unchanged:
                unchangedCount += 1
                backOffIfIdle()
                return true
            case .needsObservation: return await giveUp()
            case .expired:
                droppedCount += 1
                nextSend = .now + currentInterval
            case .frame(let frame):
                pending = frame
                outcome = nil
                sentCount += 1
                do { try await source.send(frame) } catch {
                    // Consent, the connection or the window went away. Their owners report it.
                    stop()
                    return false
                }
                let result = await reply()
                guard isActive, !Task.isCancelled else { return false }
                pending = nil
                switch result {
                case .bound:
                    currentInterval = isActionBoosted()
                        ? cadence.minInterval
                        : max(cadence.minInterval, min(cadence.baseInterval, scaled(currentInterval, by: 1.0 / cadence.idleFactor)))
                    nextSend = .now + currentInterval
                    return true
                case .unchanged:
                    backOffIfIdle()
                    nextSend = .now + currentInterval
                    return true
                case .retry:
                    currentInterval = scaled(currentInterval, by: cadence.backoffFactor)
                    nextSend = .now + currentInterval
                    continue
                case .failed: return await giveUp()
                }
            }
        }
        return await giveUp()
    }

    private func reply() async -> Outcome {
        if outcome == nil, isActive {
            let limit = replyLimit
            let timer = Task { [weak self] in
                do { try await Task.sleep(for: limit) } catch { return }
                self?.settle(.failed)
            }
            await withCheckedContinuation { waiter = $0 }
            timer.cancel()
        }
        return outcome ?? .failed
    }

    private func giveUp() async -> Bool {
        // The replacement observation must not inherit this task's cancellation.
        task = nil
        stop()
        await source.observeAgain()
        return false
    }
}
