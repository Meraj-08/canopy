import CanopyBrainClient
import Testing
@testable import Canopy

@MainActor
struct LiveConnectionHealthIntegrationTests {
    @Test func disconnectStopsTheTurnAndOnlyANewConnectionCanShowRecovery() async {
        let session = LiveSessionController(foreground: { nil })
        let health = session.connectionHealth
        let original = health.beginAttempt()
        session.connectionState = .connected
        session.statusLine = "Looking at your request…"
        session.isRunning = true
        session.companion.transition(to: .thinking, text: session.statusLine)

        var oldPong: BrainTransportPong?
        health.connected(original) { oldPong = $0 }
        oldPong?(false)
        #expect(health.indicator?.title == "Slow connection")
        #expect(session.statusLine == "Looking at your request…")
        #expect(session.companion.state == .thinking)

        await session.handleServerEvent(.disconnected)
        #expect(session.connectionState == .disconnected)
        #expect(!session.isRunning && session.connection == nil)
        #expect(health.indicator == nil)

        let fresh = health.beginAttempt()
        #expect(health.indicator?.title == "Reconnecting…")
        health.connected(original, ping: { _ in Issue.record("A retired socket must not send a probe") })
        #expect(health.indicator == .reconnecting)
        health.connected(fresh, ping: { _ in })
        #expect(health.indicator?.title == "Connection recovered")

        session.setHUDVisible(false)
        #expect(health.indicator == nil)
        health.retrying(fresh)
        #expect(health.indicator == nil)
    }

    @Test func privateTransportLossDoesNotCarryReconnectState() async {
        let session = LiveSessionController(foreground: { nil })
        session.conversations.setPrivate(true)
        #expect(session.conversations.isPrivate)
        let health = session.connectionHealth
        health.connected(health.beginAttempt(), ping: { $0(false) })
        #expect(health.indicator == .slow)

        await session.handleServerEvent(.disconnected)
        #expect(health.indicator == nil)
        health.beginAttempt()
        #expect(health.indicator == nil)
    }
}
