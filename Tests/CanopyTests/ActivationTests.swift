import Foundation
import Testing
@testable import Canopy

@MainActor
struct ActivationTests {
    @Test func activationWithoutGrantsRequiresNoTrialTaskOrPermissionPrompt() throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        let host = try #require(run.introduction)
        #expect(host.screen.step.title == "Hi, I’m Canopy.")
        host.send(.activate)
        #expect(!host.screen.showsActivation)
        host.send(.next)
        host.send(.next)
        #expect(host.screen.permissions.all.map { $0.0 } == [.screenRecording, .accessibility, .microphone])
        host.send(.next)
        #expect(host.screen.showsActivation)
        #expect(host.screen.listeningDetail.contains("typing"))
        host.send(.tryTask)
        #expect(!host.screen.showsActivation)
        host.send(.back)
        #expect(host.screen.showsActivation)
        host.send(.activate)
        #expect(mac.asked.isEmpty && run.runner.started.isEmpty)
        #expect(mac.launch().introduction == nil)
    }

    @Test func temporaryAppLocationsNeedInstallation() {
        for path in ["/private/var/folders/temp/AppTranslocation/id/d/Canopy.app", "/Volumes/MissingCanopyImage/Canopy.app"] {
            #expect(CanopyInstallLocation.requiresMove(URL(fileURLWithPath: path)))
        }
        for path in ["/Applications/Canopy.app", "/Users/test/Applications/Canopy.app", "/tmp/Canopy"] {
            #expect(!CanopyInstallLocation.requiresMove(URL(fileURLWithPath: path)))
        }
    }

    @Test func delegateBindingStartsCloudOnceWithMicrophoneDenied() throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        let host = try #require(run.introduction)
        let delegate = CanopyAppDelegate()
        run.session.microphoneAllowed = { false }
        var shows = 0
        CanopyAppDelegate.configureActivation(host, choices: run.choices, shortcut: delegate.shortcut) {
            shows += 1
            run.session.setHUDVisible(true)
            run.session.listenOnDeliberateOpen(optedIn: run.choices.listenOnOpen)
        }
        host.send(.next)
        host.send(.next)
        host.send(.next)
        host.send(.listenOnOpen(true))
        #expect(!run.session.liveEnabled)
        host.send(.activate)
        host.send(.activate)
        #expect(shows == 1 && mac.asked.isEmpty)
        #expect(!run.session.liveEnabled && run.session.confirmedVoice == nil)
        run.session.draft.editorText.wrappedValue = "Where should I start?"
        #expect(run.session.draft.isTypedSubmission("Where should I start?"))
    }
}
