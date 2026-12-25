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
        let observeAgain: @MainActor () async -> Void

        package init(candidate: @escaping @MainActor () async -> Candidate,
                     send: @escaping @MainActor (CapturedObservationFrame) async throws -> Void,
                     bind: @escaping @MainActor (CapturedObservationFrame) -> Bool,
                     observeAgain: @escaping @MainActor () async -> Void) {
            self.candidate = candidate
            self.send = send
            self.bind = bind
            self.observeAgain = observeAgain
        }
    }

    private enum Outcome { case bound, retry, failed }

    /// The Brain refuses pictures less than half a second apart.
    package static let interval = Duration.seconds(1)
    package static let replyLimit = Duration.seconds(3)
    static let maxAttempts = 4
    /// Refusals that a later picture can get past.
    static let retryable: Set<String> = ["rate_limited", "stale_frame", "action_pending"]

    private let source: Source
    private let interval, replyLimit: Duration
    private var task: Task<Void, Never>?
    private var pending: CapturedObservationFrame?
    private var outcome: Outcome?
    private var waiter: CheckedContinuation<Void, Never>?
    private var nextSend = ContinuousClock.now
    package private(set) var isActive = false
    package private(set) var acceptedCount = 0

    package init(source: Source, interval: Duration = VisionFramePump.interval,
                 replyLimit: Duration = VisionFramePump.replyLimit) {
        self.source = source
        self.interval = interval
        self.replyLimit = replyLimit
    }

    package func start(_ updates: AsyncStream<ObservationWakeup>) {
        guard task == nil, !isActive else { return }
        isActive = true
        // The first picture went out with the observation itself.
        nextSend = .now + interval
        task = Task { [weak self] in
            // The window may have changed before this subscription existed.
            guard await self?.offer() == true else { return }
            for await update in updates {
                // A moved or lost window belongs to the observation watch.
                guard !Task.isCancelled, case .freshSnapshot = update else { break }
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
        } else {
            settle(reason.map(Self.retryable.contains) == true ? .retry : .failed)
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
            case .unchanged: return true
            case .needsObservation: return await giveUp()
            case .expired: nextSend = .now + interval
            case .frame(let frame):
                pending = frame
                outcome = nil
                do { try await source.send(frame) } catch {
                    // Consent, the connection or the window went away. Their owners report it.
                    stop()
                    return false
                }
                let result = await reply()
                guard isActive, !Task.isCancelled else { return false }
                pending = nil
                nextSend = .now + interval
                switch result {
                case .bound: return true
                case .retry: continue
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
