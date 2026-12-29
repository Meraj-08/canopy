import Foundation
import Testing
@testable import Canopy

@MainActor
struct ActivationTests {
    @Test func activationRequiresAReplyButNoTrialTaskOrPermissionPrompt() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        let host = try #require(run.introduction)
        #expect(host.screen.step.title == "Hi, I’m Canopy.")
        host.send(.activate)
        host.send(.next)
        host.send(.next)
        host.send(.finish)
        #expect(host.screen.step == .model && !host.screen.models.canContinue)
        try await run.checkSetupModel()
        host.send(.next)
        #expect(host.screen.permissions.all.map { $0.0 } == [.screenRecording, .accessibility, .microphone])
        host.send(.next)
        #expect(host.screen.showsActivation)
        #expect(host.screen.listeningDetail.contains("typing"))
        let delegate = CanopyAppDelegate()
        let shortcut = AssistantShortcutController(assistant: delegate.assistant, session: run.session, defaults: mac.defaults)
        var starts = 0
        host.configureActivation(choices: run.choices, shortcut: shortcut) { starts += 1 }
        host.send(.selectShortcut(.disabled))
        #expect(host.screen.preferredShortcut == .disabled)
        host.send(.listenOnOpen(true))
        #expect(!run.choices.listenOnOpen)
        mac.granted.insert(.microphone)
        host.send(.listenOnOpen(true))
        #expect(!host.screen.canChangeLaunchListening)
        #expect(!run.choices.listenOnOpen && !run.session.liveEnabled)
        run.choices.setListenOnOpen(true)
        mac.granted = []
        host.send(.recheckAccess)
        #expect(host.screen.canChangeLaunchListening)
        host.send(.listenOnOpen(false))
        #expect(!run.choices.listenOnOpen)
        host.send(.activate)
        host.send(.activate)
        #expect(starts == 1 && mac.asked.isEmpty && run.runner.started.isEmpty)
        #expect(mac.launch().introduction == nil)
    }

    @Test func changingTheCheckedSelectionPreventsActivation() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        let host = try #require(run.introduction)
        host.send(.next)
        try await run.checkSetupModel()
        host.send(.next)
        host.send(.next)
        #expect(host.screen.showsActivation)
        #expect(run.session.preferences.update { $0.preferredPlannerModel = nil })
        host.send(.activate)
        #expect(host.screen.step == .model && !host.screen.models.canContinue)
        #expect(run.session.preferences.value.step != .finished)
    }

    @Test func replayDoesNotPersistChangesOrStartListening() throws {
        let mac = TestMac()
        defer { mac.erase() }
        mac.defaults.set(true, forKey: "canopy.setup.completed")
        mac.granted.insert(.microphone)
        let run = mac.launch()
        let host = OnboardingHost(session: run.session, connections: run.connections, permissions: run.permissions,
                                  store: OnboardingStore(defaults: mac.defaults), runner: run.runner)
        let delegate = CanopyAppDelegate()
        let shortcut = AssistantShortcutController(assistant: delegate.assistant, session: run.session, defaults: mac.defaults)
        host.configureActivation(choices: run.choices, shortcut: shortcut) { Issue.record("Replay activated Canopy") }
        for _ in 0..<3 { host.send(.next) }
        host.send(.selectShortcut(.disabled))
        host.send(.listenOnOpen(true))
        host.send(.activate)
        #expect(shortcut.preferred == .controlSpace && !run.choices.listenOnOpen)
        #expect(mac.launch().introduction == nil)
    }

    @Test func oldTrialStepReviewsNewAccessBeforeActivation() {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        #expect(run.session.preferences.update { $0.step = .firstTask })
        #expect(mac.launch().introduction?.screen.step == .permissions)
    }

    @Test func temporaryAppLocationsNeedInstallation() {
        for path in ["/private/var/folders/temp/AppTranslocation/id/d/Canopy.app", "/Users/test/Downloads/Canopy.app", "/tmp/Canopy.app"] {
            #expect(CanopyInstallLocation.requiresMove(URL(fileURLWithPath: path), readOnly: { _ in false }))
        }
        for path in ["/Applications/Canopy.app", "/Users/test/Applications/Canopy.app", "/tmp/Canopy"] {
            #expect(!CanopyInstallLocation.requiresMove(URL(fileURLWithPath: path)))
        }
        let external = URL(fileURLWithPath: "/Volumes/External/Applications/Canopy.app")
        #expect(CanopyInstallLocation.requiresMove(external, readOnly: { _ in true }))
        #expect(!CanopyInstallLocation.requiresMove(external, readOnly: { _ in false }))
        #expect(!CanopyInstallLocation.requiresMove(external, readOnly: { _ in nil }))
    }

    @Test func delegateBindingStartsCloudOnceWithMicrophoneDenied() async throws {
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
        #expect(host.screen.step == .model)
        try await run.checkSetupModel()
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
