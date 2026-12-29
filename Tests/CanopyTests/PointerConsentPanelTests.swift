import AppKit
@testable import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

/// Regression coverage for explicit Act pointer-access prompts, non-retrying pointer
/// decisions, draft preservation, and approval/unknown-outcome display invariants.
@MainActor
struct PointerConsentPanelTests {
    private let domain = "PointerConsentPanelTests." + UUID().uuidString
    private var defaults: UserDefaults { UserDefaults(suiteName: domain)! }

    private func makeSession(foreground: @escaping @MainActor () -> DesktopTarget? = { nil }) -> LiveSessionController {
        LiveSessionController(defaults: defaults, foreground: foreground)
    }

    private func makePanel(_ session: LiveSessionController, mode: PipMode? = nil) -> PanelConnection {
        PanelConnection(
            session: session,
            stopPending: false,
            mode: mode ?? session.chosenMode,
            openPip: {},
            openHistory: {},
            openSettings: {},
            hidePip: {},
            closePanel: {}
        )
    }

    private func nothingStarted(_ session: LiveSessionController) -> Bool {
        !session.isRunning
            && [.disconnected, .stopped].contains(session.connectionState)
            && session.grant == nil
            && session.authority == nil
            && session.lastGoalText.isEmpty
            && (session.conversations.selectedConversation?.entries ?? []).isEmpty
    }

    @Test func needsPointerPromptExplainsScopeDurationNextEffectAndAccurateDenial() throws {
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = makeSession()
        let connection = makePanel(session)
        connection.draftText.wrappedValue = "Open Calculator"
        _ = connection.perform(.submit("Open Calculator"))

        #expect(session.taskView.blocker == .needsPointer)
        let state = connection.state
        let presentation = PanelPresentation(state: state, mode: .act)
        let blocker = try #require(presentation.blocker)

        #expect(blocker.title == "Turn on pointer and keyboard for Act?")
        #expect(blocker.choices == [.init("Turn on for Act", .allowPointer), .init("Keep off", .declinePointer)])
        let line = try #require(blocker.line)
        #expect(line.contains("future Act tasks"))
        #expect(line.contains("Settings > Advanced"))
        #expect(line.contains("still ask before sensitive steps"))
        #expect(line.contains(PanelCopy.takeover))
        #expect(line.contains("without running it"))
        #expect(line.contains("Keep off remembers"))
        #expect(state.look(in: .act) == .waitingApproval)
        #expect(presentation.controlLabels.contains("Turn on for Act"))
        #expect(presentation.controlLabels.contains("Keep off"))
        #expect(!presentation.controlLabels.contains("Allow"))
        #expect(!presentation.controlLabels.contains("Not now"))
    }

    @Test func allowPointerPersistsConsentWithoutHiddenRetryEvenWithFocusedTarget() {
        defer { defaults.removePersistentDomain(forName: domain) }
        let target = DesktopTarget(pid: 4242, bundle: "com.apple.TextEdit", window: nil)
        let session = makeSession(foreground: { target })
        let connection = makePanel(session)

        connection.draftText.wrappedValue = "Open Calculator"
        #expect(session.draft.isTypedSubmission("Open Calculator"))
        _ = connection.perform(.submit("Open Calculator"))

        #expect(session.taskView.blocker == .needsPointer)
        #expect(session.draft.text == "Open Calculator")
        #expect(session.draft.isTypedSubmission("Open Calculator"))
        #expect(!session.preferences.effective.driveConsent)
        #expect(nothingStarted(session))

        // Turning on pointer access saves consent and clears the blocker without running the draft.
        _ = connection.perform(.allowPointer)
        #expect(session.preferences.effective.driveConsent)
        #expect(session.preferences.value.pointerAnswered == true)
        #expect(session.taskView.blocker == nil)
        #expect(session.draft.text == "Open Calculator")
        #expect(session.draft.isTypedSubmission("Open Calculator"))
        #expect(nothingStarted(session))
    }

    @Test func allowPointerProtectsEditedTypedAndVoiceReviewedDrafts() {
        defer { defaults.removePersistentDomain(forName: domain) }
        let target = DesktopTarget(pid: 4242, bundle: "com.apple.Notes", window: nil)

        // 1. Edited typed draft while .needsPointer is open must not be auto-submitted.
        do {
            let session = makeSession(foreground: { target })
            let connection = makePanel(session)
            connection.draftText.wrappedValue = "Open Calculator"
            _ = connection.perform(.submit("Open Calculator"))
            #expect(session.taskView.blocker == .needsPointer)

            connection.draftText.wrappedValue = "Open Notes"
            #expect(session.draft.isTypedSubmission("Open Notes"))

            _ = connection.perform(.allowPointer)
            #expect(session.preferences.effective.driveConsent)
            #expect(session.taskView.blocker == nil)
            #expect(session.draft.text == "Open Notes")
            #expect(session.draft.isTypedSubmission("Open Notes"))
            #expect(nothingStarted(session))
        }

        defaults.removePersistentDomain(forName: domain)

        // 2. Voice-reviewed draft must stay voice-reviewed (not typed) and must not be auto-submitted.
        do {
            let session = makeSession(foreground: { target })
            let connection = makePanel(session)
            session.draft.reviewShortcut("Open Calculator")
            #expect(session.draft.reviewingVoice)
            #expect(!session.draft.isTypedSubmission("Open Calculator"))

            _ = connection.perform(.submit(session.draft.text))
            #expect(session.taskView.blocker == .needsPointer)
            #expect(session.draft.reviewingVoice)
            #expect(!session.draft.isTypedSubmission("Open Calculator"))

            _ = connection.perform(.allowPointer)
            #expect(session.preferences.effective.driveConsent)
            #expect(session.taskView.blocker == nil)
            #expect(session.draft.text == "Open Calculator")
            #expect(session.draft.reviewingVoice)
            #expect(!session.draft.isTypedSubmission("Open Calculator"))
            #expect(nothingStarted(session))
        }

        defaults.removePersistentDomain(forName: domain)

        // 3. Pending transcript stays untouched across .allowPointer.
        do {
            let session = makeSession(foreground: { target })
            let connection = makePanel(session)
            connection.draftText.wrappedValue = "Open Calculator"
            _ = connection.perform(.submit("Open Calculator"))
            #expect(session.taskView.blocker == .needsPointer)

            session.draft.pendingTranscript = "open Safari"
            _ = connection.perform(.allowPointer)
            #expect(session.preferences.effective.driveConsent)
            #expect(session.taskView.blocker == nil)
            #expect(session.draft.text == "Open Calculator")
            #expect(session.draft.pendingTranscript == "open Safari")
            #expect(nothingStarted(session))
        }
    }

    @Test func declinePointerRemembersOffAndKeepsTypedDraftWithoutStarting() {
        defer { defaults.removePersistentDomain(forName: domain) }
        let target = DesktopTarget(pid: 4242, bundle: "com.apple.Notes", window: nil)
        let session = makeSession(foreground: { target })
        let connection = makePanel(session)

        connection.draftText.wrappedValue = "Open Calculator"
        _ = connection.perform(.submit("Open Calculator"))
        #expect(session.taskView.blocker == .needsPointer)

        _ = connection.perform(.declinePointer)
        #expect(!session.preferences.effective.driveConsent)
        #expect(session.preferences.value.pointerAnswered == true)
        #expect(session.taskView.blocker == nil)
        #expect(session.chosenMode == .act && session.activeMode == .background)
        #expect(session.draft.text == "Open Calculator")
        #expect(session.draft.isTypedSubmission("Open Calculator"))
        #expect(nothingStarted(session))
    }

    @Test func pointerChoicesAreIgnoredOutsideActAndWithoutActivePrompt() {
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = makeSession()

        // No prompt on screen: neither allow nor decline may change saved preferences.
        _ = makePanel(session, mode: .act).perform(.allowPointer)
        _ = makePanel(session, mode: .act).perform(.declinePointer)
        #expect(!session.preferences.effective.driveConsent)
        #expect(session.preferences.value.pointerAnswered == nil)

        // With .needsPointer active, Watch or Guide mode actions must not persist Act pointer choices.
        session.draft.text = "Open Calculator"
        #expect(!session.submitDraft())
        #expect(session.taskView.blocker == .needsPointer)

        for otherMode in [PipMode.watch, .guide] {
            _ = makePanel(session, mode: otherMode).perform(.allowPointer)
            _ = makePanel(session, mode: otherMode).perform(.declinePointer)
            #expect(!session.preferences.effective.driveConsent)
            #expect(session.preferences.value.pointerAnswered == nil)
            #expect(session.taskView.blocker == .needsPointer)
            #expect(nothingStarted(session))
        }
    }

    @Test func approvalPanelMailUpdateAndUnknownOutcomeInvariantsHold() throws {
        // Approval panel never steals keyboard focus or exposes itself to capture.
        let panel = ApprovalPanel.makePanel(size: CGSize(width: 440, height: 280))
        #expect(panel.styleMask.contains(.nonactivatingPanel))
        #expect(!panel.canBecomeKey)
        #expect(!panel.canBecomeMain)
        #expect(panel.sharingType == .none)

        // Mail change update card cancels prior approval and never authorizes a step.
        let updateRequest = ActionConfirmation(
            app: "Mail",
            title: "Mail changed. Previous approval canceled.",
            detail: "Account “Work” · Mailbox “Inbox”\nKeep the newest 1 of 3.",
            reason: "Start a new request to review the updated selection.",
            mailUpdate: true
        )
        let card = try #require(ApprovalCard.native(updateRequest))
        #expect(card.title == "Mail changed. Previous approval canceled.")
        #expect(card.yes == "Got it")
        #expect(card.no == "Cancel")
        #expect(card.yesAnswer == .checked)
        #expect(card.warnings.contains { $0.contains("Nothing was sent") })

        // Unknown outcomes never claim Done and never offer silent resume/retry.
        let uncertainTask = TaskView(request: "Archive old mail", app: "Mail", state: .ended(.mayHaveChanged))
        let uncertainMessage = PanelMessage(end: .mayHaveChanged, task: uncertainTask)
        #expect(uncertainMessage.title == "This may have changed something")
        #expect(uncertainMessage.choices.isEmpty)

        let unverifiedTask = TaskView(
            request: "Archive old mail",
            app: "Mail",
            steps: [TaskStepItem(id: 1, text: "Selected messages", mark: .sent)],
            state: .ended(.sentNotChecked)
        )
        let unverifiedMessage = PanelMessage(end: .sentNotChecked, task: unverifiedTask)
        #expect(unverifiedMessage.title == "Sent, please check")
        #expect(!unverifiedMessage.title.contains("Finished"))
        let unverifiedLine = try #require(unverifiedMessage.line)
        #expect(unverifiedLine.contains("Pip sent 1 step in Mail, but could not confirm the result."))
        #expect(unverifiedLine.contains("No model used."))
        #expect(!unverifiedLine.contains("Pip did"))
        #expect(unverifiedMessage.choices.isEmpty)

        // Takeover explicitly requires user choice and never resumes silently.
        let takeoverTask = TaskView(request: "Move files", app: "Finder", state: .ended(.takenOver))
        let takeoverMessage = PanelMessage(end: .takenOver, task: takeoverTask)
        #expect(takeoverMessage.title == "You took over")
        #expect(takeoverMessage.choices.map(\.action) == [.continueTask, .endTask])
    }

    @Test func needsNamesAndTextChoicesAreTruthfulAndDeclineDoesNotOpenSettings() throws {
        defer { defaults.removePersistentDomain(forName: domain) }
        var known = PanelState(
            task: TaskView(app: "Notes", blocker: .needsNamesAndText),
            savedRecipients: SavedRecipients(main: .company("OpenAI"))
        )
        let message = PanelMessage(blocker: .needsNamesAndText, state: known)
        #expect(message.choices == [.init("Open Settings", .shareNamesAlways), .init("Not now", .declineSharing)])
        #expect(message.line == "A task may go to OpenAI.")

        known.savedRecipients = SavedRecipients(main: .unknown)
        let unknownMessage = PanelMessage(blocker: .needsNamesAndText, state: known)
        #expect(unknownMessage.choices == [.init("Not now", .declineSharing)])

        let session = makeSession()
        session.taskView = TaskView(app: "Notes", blocker: .needsNamesAndText)
        var openedSettings = 0
        let connection = PanelConnection(
            session: session,
            stopPending: false,
            mode: .act,
            openPip: {},
            openHistory: {},
            openSettings: { openedSettings += 1 },
            hidePip: {},
            closePanel: {}
        )
        _ = connection.perform(.declineSharing)
        #expect(openedSettings == 0)
        #expect(session.taskView.blocker == nil)
        #expect(!session.preferences.effective.driveConsent)
    }

    @Test func blockedPreflightUpdatesCompactHUDStatusAndWatchClearsNeedsPointer() {
        defer { defaults.removePersistentDomain(forName: domain) }
        let session = makeSession()
        let connection = makePanel(session)
        connection.draftText.wrappedValue = "Open Calculator"
        _ = connection.perform(.submit("Open Calculator"))

        #expect(session.taskView.blocker == .needsPointer)
        #expect(session.hudActivity() == .waiting)
        #expect(session.hudPresentation().accessibilityValue == "Waiting for review")
        #expect(session.statusLine == "Pip needs your OK to use your pointer and keyboard.")

        // Switching to Watch clears the stale .needsPointer blocker and blocked companion state.
        session.chooseMode(.watch, openPip: {})
        #expect(session.taskView.blocker == nil)
        #expect(session.hudActivity() == .idle)
        #expect(session.statusLine == "Ready")

        // Return to Act and verify allowPointer clears blocked status cleanly.
        session.chooseMode(.act, openPip: {})
        _ = connection.perform(.submit("Open Calculator"))
        #expect(session.taskView.blocker == .needsPointer && session.hudActivity() == .waiting)
        _ = connection.perform(.allowPointer)
        #expect(session.taskView.blocker == nil && session.hudActivity() == .idle && session.statusLine == "Ready")
    }

    @Test func failedPreferenceSaveKeepsPointerPromptActionableForAllowAndDecline() {
        defer { defaults.removePersistentDomain(forName: domain) }
        defaults.set(Data("not-json".utf8), forKey: Preferences.key)
        let session = makeSession()
        #expect(session.preferences.unreadable)

        let connection = makePanel(session)
        connection.draftText.wrappedValue = "Open Calculator"
        _ = connection.perform(.submit("Open Calculator"))
        #expect(session.taskView.blocker == .needsPointer)

        _ = connection.perform(.allowPointer)
        #expect(session.taskView.blocker == .needsPointer)
        #expect(!session.preferences.effective.driveConsent)
        #expect(session.hudActivity() == .waiting)
        #expect(session.statusLine == "Canopy couldn’t save your choice. Nothing was changed.")
        #expect(session.draft.text == "Open Calculator" && nothingStarted(session))

        _ = connection.perform(.declinePointer)
        #expect(session.taskView.blocker == .needsPointer)
        #expect(!session.preferences.effective.driveConsent)
        #expect(session.preferences.value.pointerAnswered == nil)
        #expect(session.hudActivity() == .waiting)
        #expect(session.statusLine == "Canopy couldn’t save your choice. Nothing was changed.")
        #expect(session.draft.text == "Open Calculator" && nothingStarted(session))
    }
}
