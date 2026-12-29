import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

/// Canopy opens ready to act, and being ready grants nothing.
@MainActor
struct StartingModeTests {
    private let domain = "StartingModeTests." + UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: domain)! }

    private func launch() -> LiveSessionController {
        LiveSessionController(defaults: defaults, foreground: { nil })
    }

    private func panel(_ session: LiveSessionController) -> PanelConnection {
        PanelConnection(session: session, stopPending: false, mode: session.chosenMode, openPip: {}, openHistory: {},
                        openSettings: {}, hidePip: {}, closePanel: {})
    }

    private func nothingStarted(_ session: LiveSessionController) -> Bool {
        // Changing mode stops whatever was there, so a fresh session may read as stopped.
        !session.isRunning && [.disconnected, .stopped].contains(session.connectionState) && session.grant == nil && session.authority == nil &&
            session.lastGoalText.isEmpty && (session.conversations.selectedConversation?.entries ?? []).isEmpty
    }

    @Test func firstLaunchStartsInActAndGrantsNothing() {
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = launch()
        #expect(session.activeMode == .drive && session.chosenMode == .act)
        #expect(!session.preferences.value.driveConsent && !session.preferences.effective.driveConsent)
        #expect(session.preferences.value.lastMode == nil)
        #expect(nothingStarted(session))
    }

    @Test func theFirstActTaskAsksAndKeepsTheText() throws {
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = launch()
        _ = panel(session).perform(.submit("Open Calculator"))
        #expect(session.taskView.blocker == .needsPointer)
        #expect(session.draft.text == "Open Calculator")
        #expect(!session.preferences.effective.driveConsent && nothingStarted(session))

        let state = panel(session).state
        let question = try #require(PanelPresentation(state: state, mode: .act).blocker)
        #expect(question.title == "Turn on pointer and keyboard for Act?")
        #expect(question.choices.map(\.title) == ["Turn on for Act", "Keep off"])
        // Asking twice is still only asking.
        _ = panel(session).perform(.submit("Open Calculator"))
        #expect(!session.preferences.effective.driveConsent && nothingStarted(session))
    }

    @Test func notNowIsRememberedAndNeverTurnsThePointerOn() {
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = launch()
        session.draft.text = "Open Calculator"
        #expect(!session.submitDraft())
        _ = panel(session).perform(.declinePointer)
        #expect(session.taskView.blocker == nil && session.draft.text == "Open Calculator")
        #expect(!session.preferences.effective.driveConsent && nothingStarted(session))
        // Still Act to the user, working only inside the app they choose.
        #expect(session.chosenMode == .act && session.activeMode == .background)
        #expect(!session.submitDraft() && session.taskView.blocker == .noWindow)

        let again = launch()
        #expect(again.chosenMode == .act && again.activeMode == .background)
        #expect(!again.preferences.effective.driveConsent)
        again.chooseMode(.guide, openPip: {})
        again.chooseMode(.act, openPip: {})
        #expect(again.activeMode == .background && !again.preferences.effective.driveConsent)
    }

    @Test func aTaskThatNeedsThePointerSaysSoAfterNotNow() {
        defer { defaults.removePersistentDomain(forName: domain) }
        #expect(launch().preferences.update { $0.pointerAnswered = true })
        let session = launch()
        session.draft.text = "Open TextEdit, create a new blank document, and type Hello from Pip"
        #expect(!session.submitDraft() && !session.isRunning)
        #expect(session.statusLine == pointerNeededMessage)
        #expect(!session.preferences.effective.driveConsent)
    }

    @Test func missingInputMonitoringIsNamedBeforeAnythingStarts() throws {
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = launch()
        session.inputMonitoringAllowed = { false }
        session.draft.text = "Open Calculator"
        #expect(!session.submitDraft())
        // The user's own Allow comes first, then what macOS still blocks.
        var opened = 0
        var connection = panel(session)
        connection.openSettings = { opened += 1 }
        _ = connection.perform(.allowPointer)
        // Turning on pointer access saves the choice and keeps the draft without running it.
        #expect(session.preferences.effective.driveConsent && session.taskView.blocker == nil)
        #expect(session.draft.text == "Open Calculator" && nothingStarted(session))
        // The next explicit submit checks macOS Input Monitoring before anything starts.
        _ = connection.perform(.submit(session.draft.text))
        #expect(session.taskView.blocker == .noInputMonitoring && session.draft.text == "Open Calculator")
        #expect(nothingStarted(session))
        let card = try #require(PanelPresentation(state: connection.state, mode: .act).blocker)
        #expect(card.title == "Pip needs Input Monitoring" && card.choices.map(\.title) == ["Allow"])
        // Allow leads to Settings, the only place besides the introduction that asks macOS.
        _ = connection.perform(.allowInputMonitoring)
        #expect(opened == 1)
        var settings = SettingsContent(version: "", shortcuts: [], language: .india, whisperSize: "", keyCompanies: [])
        settings.pointer = true
        settings.permissions = [.inputMonitoring: .missing]
        #expect(settings.needsInputMonitoring)
        settings.permissions = [.inputMonitoring: .allowed]
        #expect(!settings.needsInputMonitoring)
        settings.permissions = [.inputMonitoring: .missing]
        settings.pointer = false
        #expect(!settings.needsInputMonitoring)
        // Guide never uses the pointer, so it does not need this.
        session.chooseMode(.guide, openPip: {})
        #expect(!session.submitDraft() && session.taskView.blocker == .noWindow)
    }

    @Test func allowIsSavedOnceAndTheTaskGoesOn() {
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = launch()
        // Allow means nothing unless the question is on screen.
        #expect(!session.allowPointer() && !session.preferences.effective.driveConsent)
        session.draft.text = "Open Calculator"
        #expect(!session.submitDraft())
        _ = panel(session).perform(.allowPointer)
        #expect(session.preferences.effective.driveConsent)
        // Turning on pointer access clears the prompt and keeps the draft without retrying it.
        #expect(session.taskView.blocker == nil && session.draft.text == "Open Calculator")
        #expect(nothingStarted(session))
        // An explicit submit now proceeds to the next check, which needs a window.
        _ = panel(session).perform(.submit(session.draft.text))
        #expect(session.taskView.blocker == .noWindow && session.draft.text == "Open Calculator")

        let again = launch()
        again.draft.text = "Open Calculator"
        #expect(!again.submitDraft() && again.taskView.blocker == .noWindow)
    }

    @Test func aRelaunchRemembersTheModeTheUserPickedAndNoPermission() {
        defer { defaults.removePersistentDomain(forName: domain) }
        let first = launch()
        first.chooseMode(.guide, openPip: {})
        #expect(first.chosenMode == .guide)
        let second = launch()
        #expect(second.activeMode == .guide && second.chosenMode == .guide)
        #expect(!second.preferences.effective.driveConsent)
        second.chooseMode(.act, openPip: {})
        #expect(launch().chosenMode == .act)
        // Pip changing mode for one lesson or example is not the user's choice.
        second.selectMode(.guide)
        #expect(launch().chosenMode == .act)
    }

    @Test func settingsFromAnEarlierVersionStartInActWithTheirOwnConsent() throws {
        for consent in [false, true] {
            defer { defaults.removePersistentDomain(forName: domain) }
            #expect(launch().preferences.update { $0.driveConsent = consent })
            let data = try #require(defaults.data(forKey: Preferences.key))
            let saved = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(saved["lastMode"] == nil)
            let session = launch()
            #expect(!session.preferences.unreadable && session.activeMode == .drive)
            #expect(session.preferences.effective.driveConsent == consent)
        }
    }

    @Test func missingAccessibilitySaysSoFirstAndKeepsTheText() {
        defer { defaults.removePersistentDomain(forName: domain) }
        for mode in [PipMode.act, .guide] {
            let session = launch()
            session.accessibilityAllowed = { false }
            session.chooseMode(mode, openPip: {})
            session.draft.text = "Open Calculator"
            #expect(!session.submitDraft())
            #expect(session.taskView.blocker == .noAccessibility && session.draft.text == "Open Calculator")
            #expect(nothingStarted(session))
        }
    }

    @Test func aMissingModelPutsTheTextBack() async throws {
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = launch()
        try #require(session.beginTurn(goal: "Tidy my notes", target: nil, mode: .drive))
        session.isRunning = true
        await session.handleServerEvent(.taskUpdated(status: "no_model", summary: "No model"))
        #expect(session.taskView.blocker == .noModel)
        #expect(session.draft.text == "Tidy my notes" && !session.isRunning)
    }

    @Test func planningOneRequestReturnsToTheModeTheUserPicked() {
        defer { defaults.removePersistentDomain(forName: domain) }
        for mode in [PipMode.act, .guide] {
            let session = launch()
            session.chooseMode(mode, openPip: {})
            let before = session.activeMode
            #expect(session.sendCommand("Open Calculator", mode: .dryRun))
            #expect(session.isRunning && session.activeMode == .dryRun)
            #expect(session.chosenMode == mode)
            session.emergencyStop(reason: "Stopped")
            #expect(!session.isRunning && session.activeMode == before && session.chosenMode == mode)
        }
    }

    @Test func aRequestThatOnlyPlansIsCalledThat() {
        #expect(EditReviewPanel.goalTitle(.dryRun) == "Let Pip plan this request?")
        #expect(EditReviewPanel.goalTitle(.drive) == "Let Pip do this request?")
    }

    @Test func oldHistoryKeepsItsTruthInTodaysWords() throws {
        let store = ConversationStore(inMemory: true)
        for mode in ["dry-run", "background", "drive", "guide"] {
            let id = try #require(store.begin(goal: "Old \(mode)", mode: mode))
            store.finish(id, status: .completed)
        }
        let entries = try #require(store.selectedConversation?.entries)
        #expect(entries.map(\.workspaceMode) == ["Preview only, nothing was changed", "Act", "Act", "Guide"])
        #expect(entries.map(\.mode) == ["dry-run", "background", "drive", "guide"])
    }

    /// The two questions and the Settings switch are the only places that may turn it on.
    @Test func onlyTheUsersOwnAnswerSetsConsent() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Sources")
        let files = try #require(FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        let setters = try files.filter {
            try String(contentsOf: $0, encoding: .utf8).contains("driveConsent = true")
        }.map(\.lastPathComponent).sorted()
        #expect(setters == ["LiveSessionController.swift", "OnboardingHost.swift"])
    }
}
