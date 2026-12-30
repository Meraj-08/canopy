import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

/// In-process simulations only. No installed app, system prompts, real model or input events.
@MainActor
struct InstallJourneyTests {
    private let local = "ollama:qwen3-vl:8b"

    private func machine() throws -> TestMac {
        let profile = try #require(InstallProbeDefaults(suiteName: "canopy.journey.\(UUID())"))
        let mac = TestMac(profile: profile)
        mac.microphoneDenied = true
        return mac
    }

    private func answer(_ run: TestMac.Run, profile: String) throws {
        let session = run.session
        try #require(run.permissions.state(.microphone) == .denied)
        session.microphoneAllowed = { false }
        session.accessibilityAllowed = { false }
        session.inputMonitoringAllowed = { false }
        session.setHUDVisible(true)
        let question = "Are you listening?"
        session.draft.editorText.wrappedValue = question
        try #require(session.draft.isTypedSubmission(question))
        let start = ContinuousClock.now
        let accepted = PanelDraftGate.submit(question, draft: session.draft, isPrivate: false) {
            session.submitDraft()
        }
        let elapsed = start.duration(to: .now)
        try #require(accepted)
        try #require(session.taskState == .ended(.reply(session.statusLine)))
        try #require(session.statusLine.contains("not listening through the microphone"))
        #expect(session.draft.text.isEmpty && session.connection == nil && session.currentTurn == nil)
        #expect(!session.micEnabled && !session.liveEnabled && !session.isRunning)
        #expect(session.grant == nil && session.authority == nil && session.windowStream == nil)
        print("Simulator \(profile) first typed submit to local reply state: \(elapsed)")
    }

    @Test func cleanOfflineFailureThenRecoveryAndOneActivation() async throws {
        let mac = try machine()
        defer { mac.erase() }
        let first = mac.launch()
        let intro = try #require(first.introduction)
        try #require(intro.screen.step == .welcome)
        #expect(first.session.conversations.conversations.isEmpty)
        intro.send(.next)
        mac.checks.answer = .failure(ModelReplyCheckError.rejected("offline"))
        await first.connections.look().value
        let attempt = try #require(first.connections.use(local, agreed: false))
        await attempt.value
        intro.refresh()
        intro.send(.next)
        try #require(intro.screen.step == .model && !intro.screen.models.canContinue)
        try #require(mac.checks.asked == [local])
        #expect(first.session.preferences.value.setupCheckedModel == nil)

        let retry = mac.launch()
        let model = try #require(retry.introduction)
        try #require(model.screen.step == .model)
        mac.checks.answer = .success(0)
        try await retry.checkSetupModel()
        model.send(.next)
        try #require(model.screen.step == .permissions)
        #expect(model.screen.permissions.microphone == .denied)
        mac.granted = [.accessibility]
        model.send(.recheckAccess)
        #expect(model.screen.permissions.accessibility == .allowed)

        mac.granted = []
        let resumed = mac.launch()
        let access = try #require(resumed.introduction)
        try #require(access.screen.step == .permissions)
        try #require(access.screen.permissions.accessibility == .revoked)
        await resumed.connections.look().value
        access.refresh()
        access.send(.next)
        try #require(access.screen.showsActivation)
        let panel = AssistantPanelController(liveSession: resumed.session, openWorkspace: {}, openHistory: {}, openSettings: {})
        let shortcut = AssistantShortcutController(assistant: panel, session: resumed.session, defaults: mac.defaults)
        var starts = 0
        access.configureActivation(choices: resumed.choices, shortcut: shortcut) { starts += 1 }
        access.send(.listenOnOpen(true))
        access.send(.activate)
        access.send(.activate)
        try #require(starts == 1 && !resumed.choices.listenOnOpen)
        try answer(resumed, profile: "clean after scripted offline recovery")
        #expect(resumed.runner.started.isEmpty && mac.asked.isEmpty)
        #expect(mac.checks.asked == [local, local])
        let reopened = mac.launch()
        #expect(reopened.introduction == nil && !reopened.session.liveEnabled)
        #expect(reopened.session.preferences.value.preferredPlannerModel == local)
        #expect(reopened.session.preferences.value.setupCheckedModel == nil)
        #expect(reopened.session.conversations.conversations.isEmpty)
    }

    @Test func upgradeRetainsHistoryAndReopensPermissionsOnlyOnce() throws {
        let mac = try machine()
        defer { mac.erase() }
        // Same legacy preferences as the standalone upgrade probe.
        mac.defaults.set(true, forKey: "canopy.setup.completed")
        mac.defaults.set(true, forKey: "canopy.localOnly")
        mac.defaults.set("ollama:qwen2.5", forKey: "canopy.preferredPlannerModel")
        mac.granted = [.accessibility, .screenRecording]
        let old = mac.launch(signature: "old")
        try #require(old.introduction == nil)
        var settings = old.settings.content
        settings.steady = true
        old.settings.apply(settings)
        let store = old.session.conversations
        let id = try #require(store.begin(goal: "Existing fixture", mode: "Guide"))
        store.finish(id, status: .completed)
        // Competing copies must never share write access to the same profile.
        let duplicate = ConversationStore(fileURL: mac.folder.appendingPathComponent("Conversations/history.json"))
        try #require(duplicate.failure == .inUse)
        #expect(duplicate.begin(goal: "Duplicate", mode: "Guide") == nil)
        duplicate.close()

        mac.granted = [.screenRecording]
        mac.checks.failLookup()
        let upgrade = mac.launch(signature: "new")
        try #require(upgrade.introduction == nil)
        #expect(upgrade.permissions.state(.accessibility) == .olderCopy)
        #expect(upgrade.settings.content.permissions[.accessibility] == .lost)
        #expect(upgrade.permissions.state(.screenRecording) == .allowed)
        #expect(upgrade.settings.content.steady)
        try answer(upgrade, profile: "upgrade offline")

        let replay = OnboardingHost(session: upgrade.session, connections: upgrade.connections,
                                    permissions: upgrade.permissions, store: OnboardingStore(defaults: mac.defaults),
                                    runner: upgrade.runner, startingAt: .permissions)
        #expect(replay.screen.permissions.accessibility == .olderCopy)
        var requests = 0
        replay.reopen = { requests += 1 }
        replay.send(.reopenCanopy)
        try #require(requests == 1)
        mac.granted.insert(.accessibility)
        let returned = mac.launch(signature: "new")
        let page = try #require(returned.introduction)
        #expect(page.screen.step == .permissions && page.screen.permissions.accessibility == .allowed)
        let again = mac.launch(signature: "new")
        #expect(again.introduction == nil && again.settings.content.steady)
        #expect(again.session.preferences.value.localOnly)
        #expect(again.session.preferences.value.preferredPlannerModel == "ollama:qwen2.5")
        let entries = try #require(again.session.conversations.selectedConversation?.entries)
        #expect(entries.map(\.id) == [id] && entries.first?.status == .completed)
        #expect(mac.checks.lookups == 0 && mac.checks.asked.isEmpty && mac.asked.isEmpty)
    }
}
