import SwiftUI
import Testing
@testable import Canopy

@MainActor
struct FirstRunPictureTests {
    @Test func freshIntroductionAndVoiceSettingsRenderOffscreen() throws {
        let mac = TestMac()
        defer { mac.erase() }
        let voice = VoiceChoice(
            defaults: mac.defaults, environment: [:],
            helper: mac.folder.appendingPathComponent("whisper-cli"), listMicrophones: { [] }
        )
        let run = mac.launch(voiceChoice: voice)
        let introduction = try #require(run.introduction)
        #expect(introduction.screen.step == .welcome)
        #expect(run.settings.content.canDownloadWhisper)

        let settings = SettingsScreen(content: .constant(run.settings.content), page: .voice,
                                      send: { _ in Issue.record("Unexpected Settings action") },
                                      saveKey: { _, _ in Issue.record("Unexpected key save") })
        try pictures("first-launch-introduction", of: OnboardingHostView(host: introduction), size: Theme.Size.onboarding)
        try pictures("first-launch-settings-voice", of: settings, size: Theme.Size.settings)

        #expect(mac.asked.isEmpty)
        #expect(run.runner.started.isEmpty)
    }

    @Test func voiceRequestOpensSettingsInitiallyAndAfterReopeningIntroduction() throws {
        let mac = TestMac()
        defer { mac.erase() }
        let voice = VoiceChoice(defaults: mac.defaults, environment: [:],
                                helper: mac.folder.appendingPathComponent("whisper-cli"), listMicrophones: { [] })
        let run = mac.launch(voiceChoice: voice)
        let introduction = try #require(run.introduction)
        introduction.openVoice = run.session.requestVoiceSettings
        introduction.send(.openVoice)
        #expect(run.session.requestedSettingsPage == .voice)

        let settings = RequestedSettings(session: run.session, content: run.settings.content)
        let initial = try RenderSupport.image(of: settings, size: Theme.Size.settings, settle: 0.2)
        #expect(run.session.requestedSettingsPage == nil)
        try RenderSupport.save(initial, "first-launch-voice-request-new-settings")

        introduction.send(.skipSetup)
        let reopened = OnboardingHost(session: run.session, connections: run.connections, permissions: run.permissions,
                                      store: OnboardingStore(defaults: mac.defaults), runner: run.runner, startingAt: .welcome)
        reopened.openVoice = run.session.requestVoiceSettings
        var requested = false
        let alreadyOpen = settings.task { @MainActor in
            await Task.yield()
            reopened.send(.openVoice)
            requested = run.session.requestedSettingsPage == .voice
        }
        let existing = try RenderSupport.image(of: alreadyOpen, size: Theme.Size.settings, settle: 0.2)
        #expect(requested)
        #expect(run.session.requestedSettingsPage == nil)
        #expect(mac.asked.isEmpty)
        try RenderSupport.save(existing, "first-launch-voice-request-existing-settings")
    }

    private struct RequestedSettings: View {
        @ObservedObject var session: LiveSessionController
        let content: SettingsContent

        var body: some View {
            SettingsScreen(content: .constant(content), requestedPage: $session.requestedSettingsPage,
                           send: { _ in Issue.record("Unexpected Settings action") },
                           saveKey: { _, _ in Issue.record("Unexpected key save") })
        }
    }

    private func pictures(_ name: String, of view: some View, size: CGSize) throws {
        for image in try RenderSupport.pictures(name, of: view, size: size) {
            #expect(image.size == size)
            #expect(RenderSupport.colourCount(image, step: 8) > 20)
        }
    }
}
