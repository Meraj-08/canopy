import CanopyBrainClient
import Combine
import Foundation

@MainActor
final class LiveConnectionHealth: ObservableObject {
    enum Indicator: Equatable {
        case slow, reconnecting, recovered
    }

    typealias Cancel = @MainActor () -> Void
    typealias Schedule = @MainActor (Duration, @escaping @MainActor () -> Void) -> Cancel

    static let slowAfter: Duration = .seconds(2)
    static let probeInterval: Duration = .seconds(5)
    static let recoveryDuration: Duration = .seconds(3)

    @Published private(set) var indicator: Indicator?
    private let schedule: Schedule
    private var attempt = UUID()
    private var reconnectOnNextAttempt = false
    private var ping: BrainTransportPing?
    private var probeTimer: Cancel?
    private var recoveryTimer: Cancel?
    private var probeOverdue = false

    init(schedule: @escaping Schedule = LiveConnectionHealth.scheduleOnContinuousClock) {
        self.schedule = schedule
    }

    @discardableResult
    func beginAttempt() -> UUID {
        let reconnecting = reconnectOnNextAttempt
        reset()
        if reconnecting { show(.reconnecting) }
        return attempt
    }

    func retrying(_ id: UUID) {
        guard id == attempt, ping == nil else { return }
        show(.reconnecting)
    }

    func connected(_ id: UUID, ping: @escaping BrainTransportPing) {
        guard id == attempt, self.ping == nil else { return }
        self.ping = ping
        if indicator == .reconnecting { showRecovered(id) }
        probe(id)
    }

    func end(_ id: UUID) {
        guard id == attempt else { return }
        reset()
    }

    func reset(transportLost: Bool = false) {
        attempt = UUID()
        reconnectOnNextAttempt = transportLost
        ping = nil
        probeTimer?()
        probeTimer = nil
        show(nil)
    }

    private func probe(_ id: UUID) {
        guard id == attempt, let ping else { return }
        probeOverdue = false
        probeTimer = schedule(Self.slowAfter) { [weak self] in
            guard let self, self.attempt == id else { return }
            self.probeOverdue = true
            self.show(.slow)
        }
        ping { [weak self] received in self?.completeProbe(id, received: received) }
    }

    private func completeProbe(_ id: UUID, received: Bool) {
        guard id == attempt else { return }
        probeTimer?()
        if !received {
            show(.slow)
        } else if !probeOverdue && indicator == .slow {
            showRecovered(id)
        }
        // Only a timely pong clears the warning. After a late pong, check
        // again now that the previous probe is no longer in flight.
        let delay = received && probeOverdue ? Duration.zero : Self.probeInterval
        probeTimer = schedule(delay) { [weak self] in self?.probe(id) }
    }

    private func showRecovered(_ id: UUID) {
        show(.recovered)
        recoveryTimer = schedule(Self.recoveryDuration) { [weak self] in
            guard let self, self.attempt == id, self.indicator == .recovered else { return }
            self.show(nil)
        }
    }

    private func show(_ value: Indicator?) {
        recoveryTimer?()
        recoveryTimer = nil
        if indicator != value { indicator = value }
    }

    private static func scheduleOnContinuousClock(_ delay: Duration,
                                                  _ action: @escaping @MainActor () -> Void) -> Cancel {
        let clock = ContinuousClock()
        let deadline = clock.now + delay
        let task = Task { @MainActor in
            do { try await clock.sleep(until: deadline) } catch { return }
            if !Task.isCancelled { action() }
        }
        return { task.cancel() }
    }
}
