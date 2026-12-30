import Testing
@testable import Canopy

@MainActor
struct OnboardingPointerIntegrationTests {
    @Test func repeatedPointerGrantNeedsSeparateExplicitStart() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        mac.granted = [.accessibility, .inputMonitoring]
        let voice = VoiceChoice(defaults: mac.defaults, environment: [:], helper: nil, listMicrophones: { [] })
        let run = mac.launch(voiceChoice: voice)
        let host = try #require(run.introduction)
        let request = OnboardingRequest.act

        host.send(.start(request))
        try #require(host.screen.task.phase == .askingPointer)

        // Deliver the grant action twice, as a rapid repeat activation might.
        host.send(.allowPointer)
        host.send(.allowPointer)
        for _ in 0..<20 { await Task.yield() }
        try #require(run.session.preferences.value.driveConsent)
        try #require(run.runner.started.isEmpty)
        #expect(run.session.grant == nil)

        host.send(.start(request))
        for _ in 0..<20 { await Task.yield() }
        #expect(run.runner.started == [request])
    }
}
