@testable import CanopyBrainClient
import CanopyCursor
import Foundation
import Testing
@testable import Canopy

@MainActor
struct AgentCursorSettingsTests {
    private func makeAction(kind: String, x: Int? = 240, y: Int? = 180) throws -> DesktopAction {
        var args: [String: Any] = [:]
        if let x { args["x"] = x }
        if let y { args["y"] = y }
        let dict: [String: Any] = [
            "cmd_id": "cmd-\(kind)",
            "kind": kind,
            "args": args
        ]
        let data = try JSONSerialization.data(withJSONObject: dict)
        return try JSONDecoder().decode(DesktopAction.self, from: data)
    }

    private func makeHarness() throws -> (UserDefaults, ConversationStore, LiveSessionController, SettingsHost, URL, () -> [URL]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("AgentCursorSettings-" + UUID().uuidString)
        let directory = folder.appendingPathComponent("Conversations")
        let domain = "AgentCursorSettings." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        let conversations = ConversationStore(fileURL: directory.appendingPathComponent("history.json"))
        let preferences = Preferences(defaults: defaults, modelExists: RetiredModels.exists)
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: conversations, preferences: preferences)
        let permissions = PermissionWatcher(
            history: PermissionGrantHistory(defaults: defaults, signature: "cursor-test"),
            read: { PermissionSnapshot(screenRecording: true, accessibility: true, microphone: false, inputMonitoring: false) },
            request: { _ in },
            windowNames: { true }
        )
        let removal = DataRemovalService(
            store: DataRemovalStore(
                anchorDirectory: folder,
                conversationsDirectory: directory,
                runHistoryDirectory: folder.appendingPathComponent("RunHistory"),
                notesStore: InMemorySecretStore(),
                apiKeysStore: session.keychain
            ),
            notificationCenter: NotificationCenter()
        )
        let host = SettingsHost(
            session: session,
            shortcut: nil,
            connections: ModelConnections(session: session, checks: ScriptedChecks()),
            permissions: permissions,
            choices: AppChoices(defaults: defaults, conversations: conversations),
            login: OpenAtLoginService(controller: FakeLogin()),
            updates: UpdateCheckService(currentVersionString: "0.1", openURL: { _ in false }),
            removal: removal,
            hasActivity: { false }
        )
        var opened: [URL] = []
        host.actions.openURL = { opened.append($0) }
        return (defaults, conversations, session, host, folder, { opened })
    }

    @Test func actionKindMapsToDistinctCursorStatesAndCoordinates() throws {
        #expect(LiveSessionController.agentCursorState(for: "click") == .click)
        #expect(LiveSessionController.agentCursorState(for: "reviewed_click") == .click)
        #expect(LiveSessionController.agentCursorState(for: "ax_press") == .click)
        #expect(LiveSessionController.agentCursorState(for: "drag") == .drag)
        #expect(LiveSessionController.agentCursorState(for: "reviewed_drag") == .drag)
        #expect(LiveSessionController.agentCursorState(for: "scroll") == .scroll)
        #expect(LiveSessionController.agentCursorState(for: "type") == .type)
        #expect(LiveSessionController.agentCursorState(for: "ax_set") == .type)
        #expect(LiveSessionController.agentCursorState(for: "unknown") == .moving)

        let withCoords = try makeAction(kind: "click", x: 320, y: 480)
        #expect(LiveSessionController.agentCursorPoint(for: withCoords) == CGPoint(x: 320, y: 480))
        let withoutCoords = try makeAction(kind: "type", x: nil, y: nil)
        #expect(LiveSessionController.agentCursorPoint(for: withoutCoords) == nil)
    }

    @Test func emergencyStopDismissesCursorWithMatchingReason() throws {
        let (defaults, conversations, session, _, folder, _) = try makeHarness()
        defer {
            conversations.close()
            try? FileManager.default.removeItem(at: folder)
            if let suite = defaults.volatileDomainNames.first { _ = suite }
        }

        session.emergencyStop(reason: "Drive stopped by human input", takeover: true)
        #expect(session.agentCursor.lifecycle.lastDismissReason == .takeover)
        #expect(!session.agentCursor.isVisible)

        session.emergencyStop(reason: "Stopped (Esc×2)")
        #expect(session.agentCursor.lifecycle.lastDismissReason == .doubleEscape)
        #expect(!session.agentCursor.isVisible)

        session.emergencyStop(reason: "User stopped")
        #expect(session.agentCursor.lifecycle.lastDismissReason == .stopped)
        #expect(!session.agentCursor.isVisible)
    }

    @Test func guideModeNeverShowsAgentCursor() throws {
        let (_, conversations, session, _, folder, _) = try makeHarness()
        defer {
            conversations.close()
            try? FileManager.default.removeItem(at: folder)
        }
        session.activeMode = .guide
        #expect(session.preferences.update { $0.driveConsent = true; $0.showAgentCursor = true })
        let action = try makeAction(kind: "click", x: 200, y: 200)
        session.showAgentCursor(for: action)
        #expect(!session.agentCursor.isVisible)
        #expect(session.agentCursor.lifecycle.lastDismissReason == .guideMode)
    }

    @Test func settingsHostPersistsCursorVisibilityPaceAndRevokeLink() throws {
        let (defaults, conversations, session, host, folder, openedURLs) = try makeHarness()
        defer {
            conversations.close()
            try? FileManager.default.removeItem(at: folder)
        }

        #expect(host.content.showAgentCursor == true)
        #expect(session.preferences.effective.agentCursorVisible == true)

        var edited = host.content
        edited.showAgentCursor = false
        edited.speed = .calm
        host.apply(edited)

        #expect(defaults.object(forKey: "canopy.showAgentCursor") as? Bool == false)
        #expect(session.preferences.effective.agentCursorVisible == false)
        #expect(session.agentCursor.lifecycle.isEnabled == false)
        #expect(session.agentCursor.lifecycle.lastDismissReason == .disabled)
        #expect(session.agentCursor.stepDurationMs == CursorSpeedPreset.calm.scrollStepDelayMs)

        // Reload preferences from the same defaults to verify persistence.
        let reloaded = Preferences(defaults: defaults, modelExists: RetiredModels.exists)
        #expect(reloaded.value.showAgentCursor == false)
        #expect(reloaded.effective.agentCursorVisible == false)

        // One-click screen permission revoke opens Screen Recording System Settings.
        host.send(.revokeScreenPermission)
        #expect(openedURLs() == [CanopyPermission.screenRecording.systemSettingsURL])
        #expect(host.content.notice?.contains("Screen Recording") == true)
    }

    @Test func preferencesRejectsCorruptLegacyShowAgentCursorType() throws {
        let domain = "AgentCursorCorrupt." + UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: domain))
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set("not-a-bool", forKey: "canopy.showAgentCursor")
        let prefs = Preferences(defaults: defaults)
        #expect(prefs.unreadable)
    }

    @Test func finishTurnDismissesActiveCursorAndPreservesEmergencyStopReason() throws {
        let (_, conversations, session, _, folder, _) = try makeHarness()
        defer {
            conversations.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        session.authority = authority
        session.activeMode = .drive
        #expect(session.preferences.update { $0.driveConsent = true; $0.showAgentCursor = true })

        let action = try makeAction(kind: "click", x: 240, y: 180)
        session.showAgentCursor(for: action)
        #expect(session.agentCursor.lifecycle.state == .click)

        // Normal turn completion clears the active cursor cleanly.
        session.finishTurn(.completed, summary: "Done")
        #expect(!session.agentCursor.isVisible)
        #expect(session.agentCursor.lifecycle.state == .hidden)
        #expect(session.agentCursor.lifecycle.lastDismissReason == .hidden)

        // Emergency stop reason (.takeover) must not be overwritten by finishTurn.
        session.showAgentCursor(for: action)
        #expect(session.agentCursor.lifecycle.state == .click)
        session.emergencyStop(reason: "Drive stopped by human input", takeover: true)
        #expect(session.agentCursor.lifecycle.state == .hidden)
        #expect(session.agentCursor.lifecycle.lastDismissReason == .takeover)
    }

    @Test func showRequiresActiveAuthorityAndDismissesOnNotSent() throws {
        let (_, conversations, session, _, folder, _) = try makeHarness()
        defer {
            conversations.close()
            try? FileManager.default.removeItem(at: folder)
        }
        session.activeMode = .drive
        #expect(session.preferences.update { $0.driveConsent = true; $0.showAgentCursor = true })
        let action = try makeAction(kind: "click", x: 240, y: 180)

        // Without active authority, Drive cursor must not appear.
        session.authority = nil
        session.showAgentCursor(for: action)
        #expect(!session.agentCursor.isVisible)
        #expect(session.agentCursor.lifecycle.lastDismissReason == .stopped)

        // With active authority, cursor shows and .notSent dismisses it immediately.
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        session.authority = authority
        session.showAgentCursor(for: action)
        #expect(session.agentCursor.lifecycle.state == .click)

        session.dismissAgentCursorIfNotSent(.refused("Permit rejected"))
        #expect(!session.agentCursor.isVisible)
        #expect(session.agentCursor.lifecycle.state == .hidden)
        #expect(session.agentCursor.lifecycle.lastDismissReason == .hidden)

        // Observed effect leaves the cursor active until turn completion/stop.
        session.showAgentCursor(for: action)
        #expect(session.agentCursor.lifecycle.state == .click)
        session.dismissAgentCursorIfNotSent(.success("Clicked"))
        #expect(session.agentCursor.lifecycle.state == .click)
    }

    @Test func unconfirmedGeneralDriveActionShowsCursorEvenWhenConfirmActionIsInstalled() throws {
        let (_, conversations, session, _, folder, _) = try makeHarness()
        defer {
            conversations.close()
            try? FileManager.default.removeItem(at: folder)
        }
        let authority = LiveExecutionAuthority(mode: .drive)
        let admitted = authority.admit(startMonitor: { { true } })
        try #require(admitted)
        session.authority = authority
        session.activeMode = .drive
        #expect(session.preferences.update { $0.driveConsent = true; $0.showAgentCursor = true })

        let action = try makeAction(kind: "click", x: 300, y: 220)
        // With reviewGesture not installed (even when confirmAction is installed for general Drive),
        // the cursor must appear for unconfirmed actions.
        session.showAgentCursorBeforeExecute(for: action, reviewGestureInstalled: false)
        #expect(session.agentCursor.lifecycle.state == .click)

        // When reviewGesture is installed, showing is deferred until gesture approval succeeds.
        session.agentCursor.dismiss(.hidden)
        session.showAgentCursorBeforeExecute(for: action, reviewGestureInstalled: true)
        #expect(session.agentCursor.lifecycle.state == .hidden)
    }
}
