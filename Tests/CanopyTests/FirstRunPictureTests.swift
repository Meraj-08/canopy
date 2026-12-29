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

    private func pictures(_ name: String, of view: some View, size: CGSize) throws {
        for image in try RenderSupport.pictures(name, of: view, size: size) {
            #expect(image.size == size)
            #expect(RenderSupport.colourCount(image, step: 8) > 20)
        }
    }
}
