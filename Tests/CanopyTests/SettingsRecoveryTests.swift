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

    #if DEBUG
    @Test func intelligenceSettingsPersistSDKOptInAndDisconnectWithoutRemovingTheKey() throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        run.settings.send(.claudeSDK(true))
        #expect(!run.settings.content.claudeSDKSelected)

        let model = PlannerModelSelection(routeID: "anthropic", modelID: "claude-sonnet-5-6")
        try #require(run.session.saveChosenModel(model))
        try mac.keys.setSecret("fixture", for: "ANTHROPIC_API_KEY")
        run.settings.refresh()
        #expect(run.settings.content.canSelectClaudeSDK)
        run.settings.send(.claudeSDK(true))
        #expect(run.settings.content.claudeSDKSelected)

        let restored = mac.launch()
        #expect(restored.settings.content.claudeSDKSelected)
        restored.settings.send(.claudeSDK(false))
        #expect(!restored.settings.content.claudeSDKSelected)
        #expect(restored.session.preferredPlannerModel == nil)
        #expect(try mac.keys.getSecret(for: "ANTHROPIC_API_KEY") == "fixture")
        #expect(restored.runner.started.isEmpty)
    }

    @Test func sdkRequiresExplicitDisconnectBeforeUsingAHostedModel() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        let sonnet = PlannerModelSelection(routeID: "anthropic", modelID: "claude-sonnet-5-6")
        let hosted = try #require(APIKeyCandidate(hosted: .deepSeekFlash))
        try #require(run.session.saveChosenModel(sonnet))
        try mac.keys.setSecret("sdk-fixture", for: "ANTHROPIC_API_KEY")
        run.settings.send(.claudeSDK(true))

        let restored = mac.launch()
        #expect(restored.settings.content.claudeSDKSelected)
        #expect(restored.session.preferredPlannerModel == sonnet)
        let rejected = await restored.connections.testAndUse(hosted, key: "hosted-fixture")
        #expect(rejected?.contains("Settings → Intelligence") == true)
        #expect(mac.checks.asked.isEmpty)
        #expect(restored.session.preferredPlannerModel == sonnet)
        #expect(restored.session.claudeSDKSelected)
        #expect(restored.connections.entry(hosted.model.providerSpec)?.row.state != .working)
        #expect(try mac.keys.getSecret(for: hosted.account) == nil)

        mac.checks.findings = ScriptedChecks.everything
        await restored.connections.look().value
        let local = PlannerModelSelection(routeID: "ollama", modelID: "qwen3-vl:8b")
        let localRow = try #require(restored.connections.entry(local.providerSpec)?.row)
        restored.settings.send(.use(localRow, shareText: false, creditNotice: nil))
        #expect(restored.settings.content.notice == LiveSessionController.claudeSDKDisconnectMessage)
        let blocked = restored.connections.use(localRow.id, agreed: true)
        #expect(blocked == nil)
        await blocked?.value
        #expect(restored.connections.entry(localRow.id)?.row.state == .found)
        restored.session.selectPlannerModel(local)
        restored.session.selectPlannerModel(nil)
        #expect(!restored.session.saveChosenModel(local))
        #expect(!restored.session.saveBackupModel(local))
        #expect(restored.session.preferredPlannerModel == sonnet)
        #expect(restored.session.plannerFallback == nil)
        #expect(mac.checks.asked.isEmpty)

        restored.settings.send(.claudeSDK(false))
        let disconnected = mac.launch()
        #expect(!disconnected.session.claudeSDKSelected)
        #expect(disconnected.session.preferredPlannerModel == nil)
        #expect(try mac.keys.getSecret(for: "ANTHROPIC_API_KEY") == "sdk-fixture")

        let error = await disconnected.connections.testAndUse(hosted, key: "hosted-fixture")
        try #require(error == nil)
        await disconnected.connections.look().value
        #expect(disconnected.session.preferredPlannerModel == hosted.model)
        #expect(disconnected.session.preferences.effective.approvedHostedModel == hosted.hosted)
        #expect(disconnected.connections.entry(hosted.model.providerSpec)?.row.state == .working)
        #expect(mac.checks.asked == [hosted.model.providerSpec])
        #expect(try mac.keys.getSecret(for: hosted.account) == "hosted-fixture")
        #expect(try mac.keys.getSecret(for: "ANTHROPIC_API_KEY") == "sdk-fixture")
    }

    @Test(arguments: [false, true])
    func pendingHostedCheckCannotReplaceSonnetWhenSDKIsSelected(cancelled: Bool) async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        let sonnet = PlannerModelSelection(routeID: "anthropic", modelID: "claude-sonnet-5-6")
        let hosted = try #require(APIKeyCandidate(hosted: .deepSeekFlash))
        try #require(run.session.saveChosenModel(sonnet))
        try mac.keys.setSecret("sdk-fixture", for: "ANTHROPIC_API_KEY")
        try mac.keys.setSecret("saved-hosted-fixture", for: hosted.account)

        mac.checks.pauseNextReply()
        defer { mac.checks.releaseReply() }
        let pending = Task { await run.connections.testAndUse(hosted, key: "replacement-fixture") }
        for _ in 0..<300 {
            if mac.checks.isWaiting { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(mac.checks.isWaiting)
        run.settings.send(.claudeSDK(true))
        try #require(run.session.claudeSDKSelected)
        if cancelled { pending.cancel() }
        mac.checks.releaseReply()
        let error = await pending.value

        if !cancelled { #expect(error == LiveSessionController.claudeSDKDisconnectMessage) }
        #expect(error != nil)
        #expect(run.session.preferredPlannerModel == sonnet)
        #expect(run.session.claudeSDKSelected)
        #expect(run.connections.entry(hosted.model.providerSpec)?.row.state != .working)
        #expect(!run.connections.isChecking)
        #expect(try mac.keys.getSecret(for: hosted.account) == "saved-hosted-fixture")
        #expect(try mac.keys.getSecret(for: "ANTHROPIC_API_KEY") == "sdk-fixture")
    }
    #endif

    @Test func restoredSDKSelectionRespectsBuildAvailabilityDuringSonnetKeyReplacement() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        let candidate = try #require(APIKeyCandidate(company: "Anthropic", model: "claude-sonnet-5-6"))
        let initial = mac.launch()
        try #require(initial.session.saveChosenModel(candidate.model))
        try mac.keys.setSecret("original-fixture", for: candidate.account)
        mac.defaults.set(true, forKey: "canopy.claudeSDKSelected")

        let restored = mac.launch()
        try #require(restored.session.claudeSDKSelected)
        try #require(restored.session.preferredPlannerModel == candidate.model)
        let result = await restored.connections.testAndUse(candidate, key: "replacement-fixture")
        #if DEBUG
        #expect(result == nil)
        #expect(mac.checks.asked == [candidate.model.providerSpec])
        #expect(try mac.keys.getSecret(for: candidate.account) == "replacement-fixture")
        #else
        #expect(result == LiveSessionController.claudeSDKDisconnectMessage)
        #expect(mac.checks.asked.isEmpty)
        #expect(try mac.keys.getSecret(for: candidate.account) == "original-fixture")
        #endif
        #expect(restored.session.claudeSDKSelected)
        #expect(restored.session.preferredPlannerModel == candidate.model)

        restored.settings.send(.claudeSDK(false))
        try #require(!restored.session.claudeSDKSelected)
        let afterDisconnect = await restored.connections.testAndUse(candidate, key: "next-fixture")
        #expect(afterDisconnect == nil)
        #expect(try mac.keys.getSecret(for: candidate.account) == "next-fixture")
        #expect(restored.session.preferredPlannerModel == candidate.model)
        #expect(!restored.session.claudeSDKSelected)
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

    @Test func listeningPreferenceCannotBeEnabledBeforeVoiceIsReady() {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        var change = run.settings.content
        change.listenOnOpen = true
        run.settings.apply(change)
        #expect(!run.choices.listenOnOpen && mac.asked.isEmpty)

        mac.granted = [.microphone]
        run.settings.refreshSystemAccess()
        change = run.settings.content
        change.listenOnOpen = true
        run.settings.apply(change)
        #expect(!run.choices.listenOnOpen && mac.asked.isEmpty)

        run.choices.setListenOnOpen(true)
        run.settings.refresh()
        change = run.settings.content
        change.listenOnOpen = false
        run.settings.apply(change)
        #expect(!run.choices.listenOnOpen && !run.session.liveEnabled)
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

    @Test(arguments: ["connecting", "native action", "microphone handoff"])
    func restartRechecksIdleAtClickAndDispatch(_ busy: String) async {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        func setBusy() {
            switch busy {
            case "connecting": run.session.connectionAttempt = Task<Void, Error> {}
            case "native action": run.session.nativeActionPending = true
            default: run.session.voiceHandoff = Task {}
            }
        }
        func clearBusy() {
            run.session.connectionAttempt?.cancel()
            run.session.connectionAttempt = nil
            run.session.nativeActionPending = false
            run.session.voiceHandoff?.cancel()
            run.session.voiceHandoff = nil
        }
        defer { clearBusy() }

        #expect(run.settings.content.canRestartHelper)
        setBusy()
        run.settings.send(.restart)
        #expect(!run.settings.content.canRestartHelper)
        #expect(run.settings.content.notice == "Restart is available when Canopy is idle.")

        clearBusy()
        run.settings.refresh()
        #expect(run.settings.content.canRestartHelper)
        run.settings.send(.restart)
        setBusy()
        for _ in 0..<50 where run.settings.content.notice != "Canopy became busy. The helper was left running." {
            await Task.yield()
        }
        #expect(run.settings.content.notice == "Canopy became busy. The helper was left running.")
    }

    @Test func inputMonitoringPermissionAloneDoesNotArmEmergencyStop() {
        let mac = TestMac()
        defer { mac.erase() }
        mac.granted = [.accessibility, .inputMonitoring]
        let run = mac.launch()
        run.settings.refreshSystemAccess()
        #expect(run.settings.content.permissions[.inputMonitoring] == .allowed)
        #expect(run.settings.content.escapeReadiness == .idle)
        #expect(run.session.preferences.update { $0.driveConsent = true })
        run.settings.refreshSystemAccess()
        #expect(run.settings.content.escapeReadiness == .idle)
        mac.granted = []
        run.settings.refreshSystemAccess()
        #expect(run.settings.content.escapeReadiness == .unavailable)
    }

    @Test func activeTaskPreventsHelperRestartEvenWithStaleSettings() {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        run.session.taskStarted = true
        run.settings.send(.restart)
        #expect(!run.settings.content.canRestartHelper)
        #expect(run.settings.content.notice?.contains("idle") == true)
        #expect(run.settings.content.escapeReadiness == .unavailable)
    }

    @Test func escapeReadinessDistinguishesPermissionsFromDelivery() {
        for active in [false, true] {
            for access in [SettingsContent.Access.denied, .revoked, .allowed] {
                let state = EscapeReadiness.resolve(active: active, inputAllowed: access == .allowed,
                    accessibilityAllowed: false, tapHealthy: true, appKitInstalled: true)
                let expected: EscapeReadiness = access == .allowed ? (active ? .monitoring : .idle) : .unavailable
                #expect(state == expected)
            }
        }
        #expect(EscapeReadiness.resolve(active: true, inputAllowed: true, accessibilityAllowed: true,
                                        tapHealthy: false, appKitInstalled: false) == .unavailable)
        #expect(EscapeReadiness.resolve(active: true, inputAllowed: false, accessibilityAllowed: true,
                                        tapHealthy: false, appKitInstalled: true) == .registered)
        #expect(EscapeReadiness.registered.detail.contains("unconfirmed"))
        #expect(!EscapeReadiness.idle.detail.contains("active"))
    }

    @Test func pointerOffStillTracksInputMonitoringWithoutPrompting() {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        #expect(run.session.preferences.update { $0.driveConsent = false })
        mac.granted = [.inputMonitoring]
        run.settings.refreshSystemAccess()
        #expect(!run.settings.content.pointer)
        #expect(run.settings.content.escapeReadiness == .idle)
        run.session.taskStarted = true
        run.settings.refresh()
        #expect(run.settings.content.escapeReadiness == .unavailable)
        mac.granted = []
        run.settings.refreshSystemAccess()
        #expect(run.settings.content.permissions[.inputMonitoring] == .revoked)
        run.session.taskStarted = false
        run.settings.refresh()
        #expect(run.settings.content.escapeReadiness == .unavailable && mac.asked.isEmpty)
    }

    @Test func handshakeAndNativeDispatchPreventHelperRestart() {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        run.session.connectionAttempt = Task<Void, Error> {}
        run.settings.send(.restart)
        #expect(!run.settings.content.canRestartHelper)
        #expect(run.settings.content.notice?.contains("idle") == true)
        run.session.connectionAttempt = nil
        run.settings.refresh()
        #expect(run.settings.content.canRestartHelper)
        run.session.nativeActionPending = true
        run.settings.send(.restart)
        #expect(!run.settings.content.canRestartHelper)
        #expect(run.settings.content.notice?.contains("idle") == true)
    }

    @Test func voiceHandoffBlocksRestartEvenAfterTheButtonWasPressed() async {
        let mac = TestMac()
        defer { mac.erase() }
        let run = mac.launch()
        #expect(run.settings.content.canRestartHelper)
        run.settings.send(.restart)
        run.session.voiceHandoff = Task<Void, Never> {}
        run.settings.refresh()
        #expect(!run.settings.content.canRestartHelper)
        for _ in 0..<20 where run.settings.content.notice == nil { await Task.yield() }
        #expect(run.settings.content.notice?.contains("left running") == true)
        run.settings.send(.restart)
        #expect(run.settings.content.notice?.contains("idle") == true)
        #expect(!run.session.requiresFreshSetupPlan)
        run.session.voiceHandoff = nil
        run.settings.refresh()
        #expect(run.settings.content.canRestartHelper)
    }
}
