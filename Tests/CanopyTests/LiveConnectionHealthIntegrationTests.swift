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

    @Test func switchingChatsAfterSharingStopsCancelsThePendingHandshake() throws {
        let session = LiveSessionController(foreground: { nil }, conversations: ConversationStore(inMemory: true))
        let otherChat = session.conversations.newConversation()
        session.conversations.newConversation()
        let health = session.connectionHealth
        let oldHealthAttempt = health.beginAttempt()
        health.retrying(oldHealthAttempt)
        let pending = Task<Void, Error> { try Task.checkCancellation() }
        defer {
            pending.cancel()
            health.reset()
        }
        let gate = LiveExecutionAuthority(mode: .dryRun)
        try #require(gate.admit(detector: nil))
        session.authority = gate
        session.connectionAttempt = pending
        session.connectionState = .connecting
        session.screenCaptureEnabled = true
        let oldGeneration = session.generation

        session.setScreenCaptureEnabled(false)
        try #require(!session.liveEnabled && session.connection == nil && session.connectionAttempt != nil)
        try #require(session.canInstallConnection(gate))
        session.conversations.select(otherChat)

        #expect(session.conversations.selectedID == otherChat)
        #expect(pending.isCancelled && session.connectionAttempt == nil)
        #expect(session.generation != oldGeneration && !session.canInstallConnection(gate))
        #expect(session.connectionState == .disconnected && health.indicator == nil)
        health.connected(oldHealthAttempt, ping: { _ in Issue.record("A retired handshake must not start a probe") })
        health.connected(health.beginAttempt(), ping: { $0(false) })
        #expect(health.indicator == .slow)
    }
}
