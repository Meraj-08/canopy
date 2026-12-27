import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct LiveConnectionHealthTests {
    @Test func quietComputationStaysHealthyAcrossMultiplePongs() throws {
        let clock = ManualConnectionClock()
        let health = LiveConnectionHealth(schedule: clock.schedule)
        let transport = OfflineHealthTransport()
        health.connected(health.beginAttempt(), ping: transport.ping)

        for _ in 0..<12 {
            clock.advance(by: .seconds(1))
            try transport.reply(true)
            #expect(health.indicator == nil)
            clock.advance(by: LiveConnectionHealth.probeInterval)
            #expect(health.indicator == nil)
        }
        #expect(transport.count == 13)
    }

    @Test func overduePongRequiresASecondTimelyPongAndRecoveryExpires() throws {
        let clock = ManualConnectionClock()
        let health = LiveConnectionHealth(schedule: clock.schedule)
        let transport = OfflineHealthTransport()
        health.connected(health.beginAttempt(), ping: transport.ping)

        clock.advance(by: .milliseconds(1999))
        #expect(health.indicator == nil)
        clock.advance(by: .milliseconds(1))
        #expect(health.indicator == .slow)
        clock.advance(by: .seconds(30))
        #expect(transport.count == 1)

        try transport.reply(true)
        clock.advance(by: .zero)
        #expect(transport.count == 2)
        #expect(health.indicator == .slow)
        try transport.reply(true)
        #expect(health.indicator == .recovered)
        clock.advance(by: LiveConnectionHealth.recoveryDuration)
        #expect(health.indicator == nil)
    }

    @Test func failedPongCanRecoverWithoutAnyNewApplicationMessage() throws {
        let clock = ManualConnectionClock()
        let health = LiveConnectionHealth(schedule: clock.schedule)
        let transport = OfflineHealthTransport()
        health.connected(health.beginAttempt(), ping: transport.ping)

        try transport.reply(false)
        #expect(health.indicator == .slow)
        clock.advance(by: LiveConnectionHealth.probeInterval)
        try transport.reply(true)
        #expect(health.indicator == .recovered)
    }

    @Test func reconnectLabelRequiresAnAttemptAndRecoveryRequiresAnInstalledTransport() throws {
        let clock = ManualConnectionClock()
        let health = LiveConnectionHealth(schedule: clock.schedule)
        let oldTransport = OfflineHealthTransport()
        let old = health.beginAttempt()
        health.connected(old, ping: oldTransport.ping)

        health.reset(transportLost: true)
        #expect(health.indicator == nil)
        let failed = health.beginAttempt()
        #expect(health.indicator == .reconnecting)
        try oldTransport.reply(true)
        health.end(old)
        #expect(health.indicator == .reconnecting)
        health.end(failed)
        #expect(health.indicator == nil)

        let retry = health.beginAttempt()
        #expect(health.indicator == nil)
        health.retrying(retry)
        #expect(health.indicator == .reconnecting)
        let newTransport = OfflineHealthTransport()
        health.connected(retry, ping: newTransport.ping)
        #expect(health.indicator == .recovered)

        // A missed probe supersedes the handshake recovery, including its timer.
        clock.advance(by: LiveConnectionHealth.slowAfter)
        #expect(health.indicator == .slow)
        clock.advance(by: LiveConnectionHealth.recoveryDuration)
        #expect(health.indicator == .slow)
        health.end(retry)
        try newTransport.reply(true)
        clock.advance(by: .seconds(30))
        #expect(health.indicator == nil && newTransport.count == 1)
    }
}

@MainActor
private final class ManualConnectionClock {
    private struct Timer {
        let deadline: Duration
        let action: @MainActor () -> Void
    }

    private var now: Duration = .zero
    private var timers: [UUID: Timer] = [:]

    func schedule(_ delay: Duration, _ action: @escaping @MainActor () -> Void) -> LiveConnectionHealth.Cancel {
        let id = UUID()
        timers[id] = Timer(deadline: now + delay, action: action)
        return { [weak self] in self?.timers.removeValue(forKey: id) }
    }

    func advance(by duration: Duration) {
        let end = now + duration
        while let next = timers.min(by: { $0.value.deadline < $1.value.deadline }), next.value.deadline <= end {
            now = next.value.deadline
            timers.removeValue(forKey: next.key)
            next.value.action()
        }
        now = end
    }
}

@MainActor
private final class OfflineHealthTransport {
    private(set) var count = 0
    private var pending: BrainTransportPong?

    func ping(_ pong: @escaping BrainTransportPong) {
        #expect(pending == nil)
        pending = pong
        count += 1
    }

    func reply(_ received: Bool) throws {
        let pong = try #require(pending)
        pending = nil
        pong(received)
    }
}
