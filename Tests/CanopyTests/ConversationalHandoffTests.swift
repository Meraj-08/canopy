import ApplicationServices
@testable import CanopyBrainClient
import CanopyOverlay
import Foundation
import Testing
@testable import Canopy

/// Real entry-point offline tests for conversational Guide-to-Act handoff:
/// both active lesson typed follow-ups and grounded non-lesson Guide targets.
@MainActor
struct ConversationalHandoffTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeTarget(pid: pid_t = 100_050, bundle: String = "com.apple.finder") throws -> DesktopTarget {
        try #require(DesktopTarget(pid: pid, bundle: bundle, window: AXUIElementCreateApplication(pid)))
    }

    private func makeSession(
        store: ConversationStore,
        foreground: @escaping @MainActor () -> DesktopTarget?
    ) -> LiveSessionController {
        let defaults = UserDefaults(suiteName: "ConversationalHandoffTests." + UUID().uuidString)!
        defaults.set(false, forKey: "canopy.autoStartBrain")
        let session = LiveSessionController(
            defaults: defaults,
            foreground: foreground,
            conversations: store,
            voiceChoice: VoiceChoice(defaults: defaults, environment: [:], helper: nil, listMicrophones: { [] })
        )
        session.setHUDVisible(true)
        session.selectMode(.guide)
        let now = now
        session.historyQueryNow = { now }
        return session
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

    @discardableResult
    private func seedGuideTurn(_ store: ConversationStore, goal: String = "Show me where the sidebar button is",
                               bundle: String = "com.apple.finder") throws -> UUID {
        let turn = try #require(ConversationTurn(store: store, requestID: UUID(), goal: goal,
                                                 target: bundle, mode: .guide))
        turn.receiveReply("The Show Sidebar button is highlighted.")
        turn.finish(.preview, summary: "Highlighted Show Sidebar")
        return turn.entryID
    }

    @Test func lessonTypedHandoffAcceptsNaturalUnambiguousPhrasesAndRejectsUnsafeInputs() {
        let accepted = [
            "You do it",
            "you do it.",
            "Do it",
            "Do it!",
            "Pip, you do it",
            "Canopy, do it.",
            "Actually, you do it",
            "Please do this step",
            "You do this",
            "Do this",
            "Do it for me",
            "You do this for me",
            "Take over",
            "Okay, you take over",
            "Go ahead and do it",
            "Go ahead and do this",
        ]
        for phrase in accepted {
            #expect(PhotoshopLesson.acceptsTypedHandoff(phrase, waitingForClick: true), "\(phrase)")
            #expect(!PhotoshopLesson.acceptsTypedHandoff(phrase, waitingForClick: false), "\(phrase)")
        }

        // Quoted, negated, question-marked, partial, compound, and generic catch-all inputs must be rejected.
        let rejected = [
            "",
            "   ",
            "\"You do it\"",
            "“Do it”",
            "'You do it'",
            "Say do it",
            "Type you do it",
            "Don't do it",
            "Do not do it",
            "Actually, don't you do it",
            "Never take over",
            "You do it?",
            "Do it?",
            "Can you do it?",
            "You do",
            "Do",
            "Actually",
            "Do it and save",
            "You do it then close",
            "Continue",
            "Next",
            "Click",
            "Press",
            "OK",
            "Yes",
            "Go ahead",
            "Remove Background",
        ]
        for phrase in rejected {
            #expect(!PhotoshopLesson.acceptsTypedHandoff(phrase, waitingForClick: true), "\(phrase)")
        }
    }

    @Test func groundedGuideFollowUpStagesReviewableActDraftWithoutClickingOrEscalating() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_051, bundle: "com.apple.finder")
        var current: DesktopTarget? = window
        let session = makeSession(store: store, foreground: { current })
        try seedGuideTurn(store)

        session.boundTarget = window
        session.guidanceTargetLabel = { ref in ref == 7 ? "Show Sidebar" : nil }
        session.annotationStore.add(ScreenAnnotation(
            id: "element-7",
            kind: .circle,
            rect: CGRect(x: 10, y: 20, width: 44, height: 24),
            elementRef: 7
        ))

        let guidePanel = makePanel(session, mode: .guide)
        guidePanel.draftText.wrappedValue = "You do it"
        _ = guidePanel.perform(.submit("You do it"))

        // Stages a reviewable draft naming the verified control and app; never clicks or auto-switches mode.
        #expect(session.draft.text == "Press “Show Sidebar” in finder")
        #expect(session.draft.followUpReview?.mode == .drive)
        #expect(session.draft.followUpReview?.target == window)
        #expect(session.draft.notice.contains("Switch to Act"))
        #expect(session.draft.notice.contains("Settings > Safety"))
        #expect(session.draft.notice.contains("Nothing has been sent."))
        #expect(session.activeMode == .guide)
        #expect(!session.isRunning && session.grant == nil && session.authority == nil)

        // Submitting while still in Guide mode refuses and keeps the draft unsent.
        _ = guidePanel.perform(.submit(session.draft.text))
        #expect(!session.isRunning && session.grant == nil)

        // Switching to Act on a different window voids the reviewed follow-up target.
        let otherWindow = try makeTarget(pid: 100_052, bundle: "com.apple.Notes")
        current = otherWindow
        session.chooseMode(.act, openPip: {})
        #expect(session.preferences.update { $0.driveConsent = true; $0.pointerAnswered = true })
        let actPanel = makePanel(session, mode: .act)
        _ = actPanel.perform(.submit(session.draft.text))
        #expect(!session.isRunning && session.grant == nil)
        #expect(session.draft.notice.contains("changed"))
    }

    @Test func groundedGuideFollowUpRoutesThroughProductionPointerGateAfterModeSwitch() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_053, bundle: "com.apple.finder")
        var focusedWindow: DesktopTarget? = window
        let session = makeSession(store: store, foreground: { focusedWindow })
        let voice = PipLiveVoiceControl(session: session, openSettings: {})
        #expect(voice.issue == .helper)
        voice.microphoneAction()
        #expect(!session.micEnabled && session.confirmedVoice == nil)
        #expect(!session.screenCaptureEnabled)
        try seedGuideTurn(store)

        session.boundTarget = window
        session.guidanceTargetLabel = { ref in ref == 12 ? "Show Toolbar" : nil }
        session.annotationStore.add(ScreenAnnotation(
            id: "element-12",
            kind: .circle,
            rect: CGRect(x: 15, y: 25, width: 60, height: 26),
            elementRef: 12
        ))

        let guidePanel = makePanel(session, mode: .guide)
        guidePanel.draftText.wrappedValue = "Do this step"
        _ = guidePanel.perform(.submit("Do this step"))
        #expect(session.draft.text == "Press “Show Toolbar” in finder")
        #expect(!session.preferences.effective.driveConsent)

        // User explicitly switches to Act on the same window; submitting hits the production pointer gate first.
        session.chooseMode(.act, openPip: {})
        let actPanel = makePanel(session, mode: .act)
        _ = actPanel.perform(.submit(session.draft.text))
        #expect(session.taskView.blocker == .needsPointer)
        #expect(session.draft.text == "Press “Show Toolbar” in finder")
        #expect(!session.isRunning && session.grant == nil)

        let draft = session.draft.text
        _ = actPanel.perform(.allowPointer)
        #expect(session.preferences.effective.driveConsent)
        #expect(session.draft.text == draft)
        #expect(!session.isRunning && session.connection == nil && session.grant == nil)

        focusedWindow = nil
        _ = actPanel.perform(.submit(draft))
        #expect(!session.isRunning && session.authority == nil)
        #expect(session.grant == nil && session.draft.text == draft)

        // Stop from the same panel must not replay the rejected handoff or erase ordinary typed text.
        _ = actPanel.perform(.fillCommand("Show me another option."))
        _ = actPanel.perform(.stop)
        #expect(session.draft.text == "Show me another option.")
        #expect(!session.isRunning && session.grant == nil && session.connection == nil)
        #expect(!session.micEnabled && !session.screenCaptureEnabled)
    }

    @Test func staleAmbiguousChangedAndStoppedGuideTargetsNeverStageOrClick() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_054, bundle: "com.apple.finder")
        let otherWindow = try makeTarget(pid: 100_055, bundle: "com.apple.TextEdit")

        // 1. Ambiguous: two highlighted controls must ask, never stage or click.
        do {
            let session = makeSession(store: store, foreground: { window })
            try seedGuideTurn(store)
            session.boundTarget = window
            session.guidanceTargetLabel = { _ in "Show Sidebar" }
            session.annotationStore.add(ScreenAnnotation(id: "element-1", kind: .circle, rect: .init(x: 0, y: 0, width: 20, height: 20), elementRef: 1))
            session.annotationStore.add(ScreenAnnotation(id: "element-2", kind: .circle, rect: .init(x: 30, y: 0, width: 20, height: 20), elementRef: 2))

            let panel = makePanel(session, mode: .guide)
            panel.draftText.wrappedValue = "You do it"
            _ = panel.perform(.submit("You do it"))
            #expect(session.draft.text == "You do it")
            #expect(session.draft.followUpReview == nil)
            #expect(session.draft.notice.contains("More than one target"))
            #expect(!session.isRunning && session.grant == nil)
        }

        // 2. Ungrounded annotation (no elementRef) must ask, never stage or click.
        do {
            let session = makeSession(store: store, foreground: { window })
            try seedGuideTurn(store)
            session.boundTarget = window
            session.annotationStore.add(ScreenAnnotation(id: "free-1", kind: .box, rect: .init(x: 0, y: 0, width: 50, height: 50), elementRef: nil))

            let panel = makePanel(session, mode: .guide)
            panel.draftText.wrappedValue = "Do it"
            _ = panel.perform(.submit("Do it"))
            #expect(session.draft.text == "Do it")
            #expect(session.draft.followUpReview == nil)
            #expect(session.draft.notice.contains("ungrounded"))
            #expect(!session.isRunning && session.grant == nil)
        }

        // 3. Target window changed before handoff -> clears guidance and asks.
        do {
            var current: DesktopTarget? = window
            let session = makeSession(store: store, foreground: { current })
            try seedGuideTurn(store)
            session.boundTarget = window
            session.guidanceTargetLabel = { _ in "Show Sidebar" }
            session.annotationStore.add(ScreenAnnotation(id: "element-7", kind: .circle, rect: .init(x: 0, y: 0, width: 20, height: 20), elementRef: 7))

            current = otherWindow
            let panel = makePanel(session, mode: .guide)
            panel.draftText.wrappedValue = "You do it"
            _ = panel.perform(.submit("You do it"))
            #expect(session.annotationStore.items.isEmpty)
            #expect(session.draft.followUpReview == nil)
            #expect(session.draft.notice.contains("changed"))
            #expect(!session.isRunning && session.grant == nil)
        }

        // 4. Control moved or disappeared (guidanceTargetLabel returns nil) -> clears guidance and asks.
        do {
            let session = makeSession(store: store, foreground: { window })
            try seedGuideTurn(store)
            session.boundTarget = window
            session.guidanceTargetLabel = { _ in nil }
            session.annotationStore.add(ScreenAnnotation(id: "element-7", kind: .circle, rect: .init(x: 0, y: 0, width: 20, height: 20), elementRef: 7))

            let panel = makePanel(session, mode: .guide)
            panel.draftText.wrappedValue = "Do it"
            _ = panel.perform(.submit("Do it"))
            #expect(session.annotationStore.items.isEmpty)
            #expect(session.draft.followUpReview == nil)
            #expect(session.draft.notice.contains("moved, changed, or is unavailable"))
            #expect(!session.isRunning && session.grant == nil)
        }

        // 5. Stop clears guidance so a subsequent "You do it" cannot act on a cleared highlight.
        do {
            let session = makeSession(store: store, foreground: { window })
            try seedGuideTurn(store)
            session.boundTarget = window
            session.guidanceTargetLabel = { _ in "Show Sidebar" }
            session.annotationStore.add(ScreenAnnotation(id: "element-7", kind: .circle, rect: .init(x: 0, y: 0, width: 20, height: 20), elementRef: 7))

            session.emergencyStop(reason: "Stopped")
            #expect(session.annotationStore.items.isEmpty)

            let panel = makePanel(session, mode: .guide)
            panel.draftText.wrappedValue = "You do it"
            _ = panel.perform(.submit("You do it"))
            #expect(session.draft.followUpReview == nil)
            #expect(session.draft.text == "You do it")
            #expect(!session.isRunning && session.grant == nil)
        }
    }

    @Test func privacyWatchAndNonHandoffSpeechArePreserved() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_056, bundle: "com.apple.finder")
        let session = makeSession(store: store, foreground: { window })
        try seedGuideTurn(store)

        session.boundTarget = window
        session.guidanceTargetLabel = { _ in "Show Sidebar" }
        session.annotationStore.add(ScreenAnnotation(id: "element-7", kind: .circle, rect: .init(x: 0, y: 0, width: 20, height: 20), elementRef: 7))

        // Watch mode ignores ordinary submit and leaves the draft untouched.
        session.draft.text = "keep watch draft"
        _ = makePanel(session, mode: .watch).perform(.submit("You do it"))
        #expect(session.draft.text == "keep watch draft")
        #expect(session.draft.followUpReview == nil)

        // Private mode refuses history-backed staging and sends nothing.
        session.conversations.setPrivate(true)
        let panel = makePanel(session, mode: .guide)
        panel.draftText.wrappedValue = "You do it"
        _ = panel.perform(.submit("You do it"))
        #expect(session.draft.followUpReview == nil)
        #expect(session.draft.text == "You do it")
        #expect(!session.isRunning && session.grant == nil)

        // Questions, quotes, negations, and partials never classify as TaskFollowUp.proceed.
        for nonProceed in ["You do it?", "Do it?", "\"You do it\"", "Don't do it", "Do not do it", "You do", "Do"] {
            #expect(TaskFollowUp(nonProceed) == nil, "\(nonProceed)")
        }
    }
}
