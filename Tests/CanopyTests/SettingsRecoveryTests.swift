import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct SettingsRecoveryTests {
    @Test func pagesKeepExistingRoutesAndExposeSixDestinations() {
        #expect(SettingsScreen.Page.allCases.map(\.rawValue) == [
            "General", "Voice", "Intelligence", "Permissions", "Memory & History", "Advanced"
        ])
        #expect(SettingsScreen.Page.safety == .advanced)
    }

    @Test func recheckingGrantsNeverPromptsAndRevocationSurvivesRelaunch() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        let intro = try #require(run.introduction)
        await run.permissions.ask(.microphone)
        mac.granted = [.microphone, .accessibility]
        intro.send(.recheckAccess)
        #expect(intro.screen.permissions.microphone == .allowed)
        mac.granted = []
        run.settings.send(.recheckAccess)
        #expect(run.settings.content.permissions[.microphone] == .revoked)
        #expect(run.settings.content.permissions[.accessibility] == .revoked)
        let upgraded = mac.launch(signature: "new")
        await upgraded.permissions.ask(.accessibility)
        #expect(upgraded.permissions.state(.accessibility) == .olderCopy)
        #expect(mac.asked == [.microphone, .accessibility])
        #expect(run.runner.started.isEmpty)
    }

    @Test func deniedMicDoesNotWaitForAnotherPrompt() {
        let mac = TestMac()
        defer { mac.erase() }
        let watcher = PermissionWatcher(history: PermissionGrantHistory(defaults: mac.defaults, signature: "test"),
            read: { PermissionSnapshot(screenRecording: false, accessibility: false, microphone: false,
                                       inputMonitoring: false, microphoneDenied: true) },
            request: { _ in Issue.record("Unexpected permission prompt") }, windowNames: { false })
        watcher.refresh()
        #expect(watcher.state(.microphone) == .denied)
    }

    @Test func returningFromLoginSettingsRereadsStatusAndPreviewOnlyOpensSheet() {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        #expect(!run.settings.content.login)
        mac.login.box.on = true
        run.settings.refreshSystemAccess()
        #expect(run.settings.content.login)
        run.settings.send(.previewReport)
        #expect(run.settings.sheet == .report)
        #expect(mac.asked.isEmpty)
    }

    @Test func activeTaskPreventsHelperRestartEvenWithStaleSettings() {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        run.session.taskStarted = true
        run.settings.send(.restart)
        #expect(!run.settings.content.canRestartHelper)
        #expect(run.settings.content.notice?.contains("idle") == true)
        #expect(!run.settings.content.escapeMonitorActive)
    }
}
