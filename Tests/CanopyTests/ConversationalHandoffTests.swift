import ApplicationServices
@testable import CanopyBrainClient
import CanopyOverlay
import Foundation
import Testing
@testable import Canopy

/// Real entry-point offline tests for conversational Guide-to-Act handoff:
/// active lesson typed follow-ups and grounded non-lesson Guide targets, including
/// post-stage same-window replacement (same label, changed identity), expiry,
/// changed control, Stop, pointer permission round trip, and pre-dispatch/action fences.
@MainActor
struct ConversationalHandoffTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Simulated live control inside one window whose identity/frame/label can mutate after staging.
    @MainActor
    private final class LiveControlFixture {
        var identity = UUID()
        var label: String
        var frame: CGRect
        var alive = true
        var handleElement: AXUIElement

        init(label: String, frame: CGRect = CGRect(x: 10, y: 20, width: 44, height: 24), pid: pid_t = 100_050) {
            self.label = label
            self.frame = frame
            self.handleElement = AXUIElementCreateApplication(pid)
        }

        func capture(in target: DesktopTarget) -> GroundedGuideControl {
            let capturedIdentity = identity
            let capturedLabel = label
            let capturedFrame = frame
            let capturedHandle = handleElement
            return GroundedGuideControl(
                target: target,
                label: capturedLabel,
                role: "AXButton",
                frame: capturedFrame,
                verifier: { [weak self] currentTarget in
                    guard let self, self.alive, currentTarget == target else { return false }
                    return self.identity == capturedIdentity
                        && self.label == capturedLabel
                        && self.frame == capturedFrame
                },
                handleMatcher: { candidate in
                    CFEqual(candidate, capturedHandle)
                }
            )
        }
    }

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

    @Test func groundedGuideFollowUpPositivePointerRoundTripAdmitsOnlyUnchangedControlAndBlocksRetryReplay() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_051, bundle: "com.apple.finder")
        let fixture = LiveControlFixture(label: "Show Sidebar", pid: 100_051)
        let session = makeSession(store: store, foreground: { window })
        defer { session.emergencyStop(reason: "Test cleanup") }
        try seedGuideTurn(store)

        session.boundTarget = window
        session.guidanceControl = { ref in ref == 7 ? fixture.capture(in: window) : nil }
        session.annotationStore.add(ScreenAnnotation(
            id: "element-7",
            kind: .circle,
            rect: fixture.frame,
            elementRef: 7
        ))

        let guidePanel = makePanel(session, mode: .guide)
        guidePanel.draftText.wrappedValue = "You do it"
        _ = guidePanel.perform(.submit("You do it"))

        #expect(session.draft.text == "Press “Show Sidebar” in finder")
        #expect(session.draft.followUpReview?.mode == .drive)
        #expect(session.draft.followUpReview?.target == window)
        #expect(session.draft.notice.contains("Switch to Act"))
        #expect(session.draft.notice.contains("Settings > Advanced"))
        #expect(session.activeMode == .guide)
        #expect(!session.isRunning && session.grant == nil && session.authority == nil)

        // Submitting while still in Guide tells the user to switch to Act without permanently invalidating.
        _ = guidePanel.perform(.submit(session.draft.text))
        #expect(!session.isRunning && session.grant == nil)
        #expect(session.draft.notice.contains("Switch to Act"))
        #expect(session.draft.followUpReview?.invalidated == false)

        // Explicit switch to Act preserves the grounded review, then Start hits the production pointer gate.
        session.chooseMode(.act, openPip: {})
        #expect(session.activeMode == .drive)
        let actPanel = makePanel(session, mode: .act)
        _ = actPanel.perform(.submit(session.draft.text))
        #expect(session.taskView.blocker == .needsPointer)
        #expect(session.draft.text == "Press “Show Sidebar” in finder")
        #expect(session.draft.followUpReview?.invalidated == false)
        #expect(!session.isRunning && session.grant == nil)

        // Pointer permission grant saves preference without auto-running or mutating the review.
        _ = actPanel.perform(.allowPointer)
        #expect(session.preferences.effective.driveConsent)
        #expect(session.taskView.blocker == nil)
        #expect(session.draft.text == "Press “Show Sidebar” in finder")
        #expect(session.draft.followUpReview?.invalidated == false)
        #expect(!session.isRunning && session.grant == nil)

        // Explicit Start on the unchanged live control passes acceptsFollowUp and enters Act admission.
        #expect(session.acceptsFollowUp(session.draft.text, target: window, mode: .drive, ordinarySubmission: true))
        // Prevent launching a real helper process while exercising the production submitDraft -> beginTurn path.
        session.defaults.set(false, forKey: "canopy.autoStartBrain")
        _ = actPanel.perform(.submit(session.draft.text))
        #expect(session.taskView.requiresFollowUpReview)
        #expect(session.activeGroundedGuide != nil)
        // Once consumed, Try Again must never turn the reviewed follow-up into plain retryable input.
        #expect(!session.restoreRequestForRetry())
        #expect(session.draft.text.isEmpty)
    }

    @Test func lostWindowAfterPointerGrantNeverStartsAndStopPreservesTypedDraft() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_053, bundle: "com.apple.finder")
        let fixture = LiveControlFixture(label: "Show Toolbar", pid: 100_053)
        var focusedWindow: DesktopTarget? = window
        let session = makeSession(store: store, foreground: { focusedWindow })
        let voice = PipLiveVoiceControl(session: session, openSettings: {})
        #expect(voice.issue == .helper)
        voice.microphoneAction()
        #expect(!session.micEnabled && session.confirmedVoice == nil && !session.screenCaptureEnabled)
        try seedGuideTurn(store)

        session.boundTarget = window
        session.guidanceControl = { ref in ref == 12 ? fixture.capture(in: window) : nil }
        session.annotationStore.add(ScreenAnnotation(id: "element-12", kind: .circle,
                                                     rect: fixture.frame, elementRef: 12))
        let guidePanel = makePanel(session, mode: .guide)
        guidePanel.draftText.wrappedValue = "Do this step"
        _ = guidePanel.perform(.submit("Do this step"))
        #expect(session.draft.text == "Press “Show Toolbar” in finder")

        session.chooseMode(.act, openPip: {})
        let actPanel = makePanel(session, mode: .act)
        let draft = session.draft.text
        _ = actPanel.perform(.submit(draft))
        #expect(session.taskView.blocker == .needsPointer)
        _ = actPanel.perform(.allowPointer)
        #expect(session.preferences.effective.driveConsent)
        #expect(session.draft.text == draft)
        #expect(!session.isRunning && session.connection == nil && session.grant == nil)

        focusedWindow = nil
        _ = actPanel.perform(.submit(draft))
        #expect(!session.isRunning && session.authority == nil && session.grant == nil)
        #expect(session.draft.text == draft)

        _ = actPanel.perform(.fillCommand("Show me another option."))
        _ = actPanel.perform(.stop)
        #expect(session.draft.text == "Show me another option.")
        #expect(!session.isRunning && session.grant == nil && session.connection == nil)
        #expect(!session.micEnabled && !session.screenCaptureEnabled)
    }

    @Test func sameWindowReplacementWithSameLabelChangedIdentityIsRejectedAtStartAndNeverReplays() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_052, bundle: "com.apple.finder")
        let fixture = LiveControlFixture(label: "Show Sidebar", pid: 100_052)
        let session = makeSession(store: store, foreground: { window })
        try seedGuideTurn(store)

        session.boundTarget = window
        session.guidanceControl = { ref in ref == 7 ? fixture.capture(in: window) : nil }
        session.annotationStore.add(ScreenAnnotation(id: "element-7", kind: .circle, rect: fixture.frame, elementRef: 7))

        let guidePanel = makePanel(session, mode: .guide)
        guidePanel.draftText.wrappedValue = "You do it"
        _ = guidePanel.perform(.submit("You do it"))
        #expect(session.draft.text == "Press “Show Sidebar” in finder")

        // Switch to Act and complete the pointer permission round trip.
        session.chooseMode(.act, openPip: {})
        let actPanel = makePanel(session, mode: .act)
        _ = actPanel.perform(.submit(session.draft.text))
        #expect(session.taskView.blocker == .needsPointer)
        _ = actPanel.perform(.allowPointer)
        #expect(session.preferences.effective.driveConsent && !session.isRunning)

        // Post-stage same-window replacement: exact same window, same label, same frame, NEW identity!
        let originalIdentity = fixture.identity
        fixture.identity = UUID()
        #expect(fixture.label == "Show Sidebar")

        // Explicit Start re-verifies identity, refuses with clear re-guide prompt, and never dispatches.
        _ = actPanel.perform(.submit(session.draft.text))
        #expect(!session.isRunning && session.grant == nil && session.activeGroundedGuide == nil)
        #expect(session.draft.followUpReview?.invalidated == true)
        #expect(session.draft.notice.contains("guide again"))

        // Even if the original identity reappears later, retrying Start on the stale draft must stay blocked.
        fixture.identity = originalIdentity
        _ = actPanel.perform(.submit(session.draft.text))
        #expect(!session.isRunning && session.grant == nil)
        #expect(session.draft.followUpReview?.invalidated == true)
    }

    @Test func decliningPointerInvalidatesStagedGroundedReviewAndBlocksBackgroundOrReplay() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_058, bundle: "com.apple.finder")
        let fixture = LiveControlFixture(label: "Show Sidebar", pid: 100_058)
        let session = makeSession(store: store, foreground: { window })
        try seedGuideTurn(store)

        session.boundTarget = window
        session.guidanceControl = { ref in ref == 7 ? fixture.capture(in: window) : nil }
        session.annotationStore.add(ScreenAnnotation(id: "element-7", kind: .circle, rect: fixture.frame, elementRef: 7))

        let guidePanel = makePanel(session, mode: .guide)
        guidePanel.draftText.wrappedValue = "You do it"
        _ = guidePanel.perform(.submit("You do it"))
        session.chooseMode(.act, openPip: {})

        let actPanel = makePanel(session, mode: .act)
        _ = actPanel.perform(.submit(session.draft.text))
        #expect(session.taskView.blocker == .needsPointer)

        // Declining pointer saves pointerAnswered without enabling driveConsent, switches to .background,
        // and invalidates the staged grounded review so a second Start never dispatches.
        _ = actPanel.perform(.declinePointer)
        #expect(!session.preferences.effective.driveConsent)
        #expect(session.preferences.value.pointerAnswered == true)
        #expect(session.activeMode == .background)
        #expect(session.draft.followUpReview?.invalidated == true)
        #expect(!session.isRunning && session.grant == nil)

        _ = actPanel.perform(.submit(session.draft.text))
        #expect(!session.isRunning && session.grant == nil)
        #expect(session.draft.notice.contains("guide again"))
    }

    @Test func postStageExpiryChangedControlAndStopVoidReviewAndBlockReplay() throws {
        let window = try makeTarget(pid: 100_053, bundle: "com.apple.finder")

        // 1. Expiry before Start (deterministic clock).
        do {
            let store = ConversationStore(inMemory: true, now: { now })
            let fixture = LiveControlFixture(label: "Show Toolbar", pid: 100_053)
            let session = makeSession(store: store, foreground: { window })
            var clock = ContinuousClock.now
            session.followUpNow = { clock }
            #expect(session.preferences.update { $0.driveConsent = true; $0.pointerAnswered = true })
            try seedGuideTurn(store)

            session.boundTarget = window
            session.guidanceControl = { ref in ref == 9 ? fixture.capture(in: window) : nil }
            session.annotationStore.add(ScreenAnnotation(id: "element-9", kind: .circle, rect: fixture.frame, elementRef: 9))

            let guidePanel = makePanel(session, mode: .guide)
            guidePanel.draftText.wrappedValue = "Do this step"
            _ = guidePanel.perform(.submit("Do this step"))
            session.chooseMode(.act, openPip: {})

            // Advance past 120s expiry.
            clock = clock.advanced(by: .seconds(121))
            let actPanel = makePanel(session, mode: .act)
            _ = actPanel.perform(.submit(session.draft.text))
            #expect(!session.isRunning && session.grant == nil)
            #expect(session.draft.followUpReview?.invalidated == true)
            #expect(session.draft.notice.contains("guide again"))
            // Retrying the stale draft never replays.
            _ = actPanel.perform(.submit(session.draft.text))
            #expect(!session.isRunning && session.grant == nil)
        }

        // 2. Changed control (moved frame or renamed) in same window.
        do {
            let store = ConversationStore(inMemory: true, now: { now })
            let fixture = LiveControlFixture(label: "Show Toolbar", pid: 100_053)
            let session = makeSession(store: store, foreground: { window })
            #expect(session.preferences.update { $0.driveConsent = true; $0.pointerAnswered = true })
            try seedGuideTurn(store)

            session.boundTarget = window
            session.guidanceControl = { ref in ref == 9 ? fixture.capture(in: window) : nil }
            session.annotationStore.add(ScreenAnnotation(id: "element-9", kind: .circle, rect: fixture.frame, elementRef: 9))

            let guidePanel = makePanel(session, mode: .guide)
            guidePanel.draftText.wrappedValue = "You do it"
            _ = guidePanel.perform(.submit("You do it"))
            session.chooseMode(.act, openPip: {})

            fixture.frame = fixture.frame.offsetBy(dx: 12, dy: 0)
            let actPanel = makePanel(session, mode: .act)
            _ = actPanel.perform(.submit(session.draft.text))
            #expect(!session.isRunning && session.grant == nil)
            #expect(session.draft.followUpReview?.invalidated == true)
            #expect(session.draft.notice.contains("guide again"))
        }

        // 3. Stop after staging (both before and after switching to Act) invalidates the staged review.
        for stopAfterSwitch in [false, true] {
            let store = ConversationStore(inMemory: true, now: { now })
            let fixture = LiveControlFixture(label: "Show Toolbar", pid: 100_053)
            let session = makeSession(store: store, foreground: { window })
            #expect(session.preferences.update { $0.driveConsent = true; $0.pointerAnswered = true })
            try seedGuideTurn(store)

            session.boundTarget = window
            session.guidanceControl = { ref in ref == 9 ? fixture.capture(in: window) : nil }
            session.annotationStore.add(ScreenAnnotation(id: "element-9", kind: .circle, rect: fixture.frame, elementRef: 9))

            let guidePanel = makePanel(session, mode: .guide)
            guidePanel.draftText.wrappedValue = "You do it"
            _ = guidePanel.perform(.submit("You do it"))

            if stopAfterSwitch {
                session.chooseMode(.act, openPip: {})
                session.emergencyStop(reason: "Stopped")
            } else {
                session.emergencyStop(reason: "Stopped")
                session.chooseMode(.act, openPip: {})
            }

            let actPanel = makePanel(session, mode: .act)
            _ = actPanel.perform(.submit(session.draft.text))
            #expect(!session.isRunning && session.grant == nil)
            #expect(session.draft.followUpReview?.invalidated == true)
            #expect(session.draft.notice.contains("guide again"))
            // Second attempt on stale draft still refuses.
            _ = actPanel.perform(.submit(session.draft.text))
            #expect(!session.isRunning && session.grant == nil)
        }
    }

    private func makeAction(kind: String, element: Int? = nil) throws -> DesktopAction {
        let elementJSON = element.map { ", \"element\": \($0)" } ?? ""
        let json = """
        {"cmd_id": "cmd-\(UUID().uuidString)", "kind": "\(kind)", "args": {}\(elementJSON)}
        """
        return try JSONDecoder().decode(DesktopAction.self, from: Data(json.utf8))
    }

    @Test func preDispatchAndPreActionFencesStopWhenControlChangesOrExpiresInFlight() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_054, bundle: "com.apple.finder")
        let fixture = LiveControlFixture(label: "Show Sidebar", pid: 100_054)
        let otherHandle = AXUIElementCreateApplication(100_099)
        let session = makeSession(store: store, foreground: { window })
        var clock = ContinuousClock.now
        session.followUpNow = { clock }
        session.groundedControlMatches = { ref, control in
            if ref == 7 { return control.matchesHandle(fixture.handleElement) }
            if ref == 8 { return control.matchesHandle(otherHandle) }
            return false
        }

        let control = fixture.capture(in: window)
        session.activeGroundedGuide = (control, clock.advanced(by: .seconds(60)), session.generation)
        #expect(session.validateActiveGroundedGuide(target: window))
        // Matching click/ax_press against the exact grounded control handle passes.
        #expect(session.validateActiveGroundedGuide(target: window, action: try makeAction(kind: "ax_press", element: 7)))
        #expect(session.validateActiveGroundedGuide(target: window, action: try makeAction(kind: "click", element: 7)))

        // Non-element action (e.g. coordinate pixel_click or hotkey) is refused and triggers emergencyStop.
        #expect(!session.validateActiveGroundedGuide(target: window, action: try makeAction(kind: "pixel_click", element: nil)))
        #expect(session.activeGroundedGuide == nil)
        #expect(session.statusLine.contains("did not match"))

        // Mismatched element handle (different control in the same window) is refused and triggers emergencyStop.
        session.activeGroundedGuide = (control, clock.advanced(by: .seconds(60)), session.generation)
        #expect(!session.validateActiveGroundedGuide(target: window, action: try makeAction(kind: "click", element: 8)))
        #expect(session.activeGroundedGuide == nil)
        #expect(session.statusLine.contains("did not match"))

        // Same-window same-label identity replacement in flight triggers emergencyStop and clears activeGroundedGuide.
        session.activeGroundedGuide = (control, clock.advanced(by: .seconds(60)), session.generation)
        fixture.identity = UUID()
        #expect(!session.validateActiveGroundedGuide(target: window))
        #expect(session.activeGroundedGuide == nil)
        #expect(session.statusLine.contains("guide again"))

        // Expiry in flight triggers emergencyStop and clears activeGroundedGuide (and fails O(1) groundedGuideStillValid).
        let freshControl = fixture.capture(in: window)
        session.activeGroundedGuide = (freshControl, clock.advanced(by: .seconds(10)), session.generation)
        #expect(session.groundedGuideStillValid)
        clock = clock.advanced(by: .seconds(11))
        #expect(!session.groundedGuideStillValid)
        #expect(!session.validateActiveGroundedGuide(target: window))
        #expect(session.activeGroundedGuide == nil)
        #expect(session.statusLine.contains("guide again"))
    }

    @Test func staleAmbiguousChangedAndStoppedGuideTargetsNeverStageOrClick() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_055, bundle: "com.apple.finder")
        let otherWindow = try makeTarget(pid: 100_056, bundle: "com.apple.TextEdit")

        // 1. Ambiguous: two highlighted controls must ask, never stage or click.
        do {
            let session = makeSession(store: store, foreground: { window })
            let fixture = LiveControlFixture(label: "Show Sidebar", pid: 100_055)
            try seedGuideTurn(store)
            session.boundTarget = window
            session.guidanceControl = { _ in fixture.capture(in: window) }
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
            @MainActor final class TargetBox { var value: DesktopTarget?; init(_ value: DesktopTarget?) { self.value = value } }
            let current = TargetBox(window)
            let session = makeSession(store: store, foreground: { current.value })
            let fixture = LiveControlFixture(label: "Show Sidebar", pid: 100_055)
            try seedGuideTurn(store)
            session.boundTarget = window
            session.guidanceControl = { _ in fixture.capture(in: window) }
            session.annotationStore.add(ScreenAnnotation(id: "element-7", kind: .circle, rect: .init(x: 0, y: 0, width: 20, height: 20), elementRef: 7))

            current.value = otherWindow
            let panel = makePanel(session, mode: .guide)
            panel.draftText.wrappedValue = "You do it"
            _ = panel.perform(.submit("You do it"))
            #expect(session.annotationStore.items.isEmpty)
            #expect(session.draft.followUpReview == nil)
            #expect(session.draft.notice.contains("changed"))
            #expect(!session.isRunning && session.grant == nil)
        }

        // 4. Control unavailable (guidanceControl returns nil) -> clears guidance and asks.
        do {
            let session = makeSession(store: store, foreground: { window })
            try seedGuideTurn(store)
            session.boundTarget = window
            session.guidanceControl = { _ in nil }
            session.annotationStore.add(ScreenAnnotation(id: "element-7", kind: .circle, rect: .init(x: 0, y: 0, width: 20, height: 20), elementRef: 7))

            let panel = makePanel(session, mode: .guide)
            panel.draftText.wrappedValue = "Do it"
            _ = panel.perform(.submit("Do it"))
            #expect(session.annotationStore.items.isEmpty)
            #expect(session.draft.followUpReview == nil)
            #expect(session.draft.notice.contains("moved, changed, or is unavailable"))
            #expect(!session.isRunning && session.grant == nil)
        }
    }

    @Test func privacyWatchAndNonHandoffSpeechArePreserved() throws {
        let store = ConversationStore(inMemory: true, now: { now })
        let window = try makeTarget(pid: 100_057, bundle: "com.apple.finder")
        let fixture = LiveControlFixture(label: "Show Sidebar", pid: 100_057)
        let session = makeSession(store: store, foreground: { window })
        try seedGuideTurn(store)

        session.boundTarget = window
        session.guidanceControl = { _ in fixture.capture(in: window) }
        session.annotationStore.add(ScreenAnnotation(id: "element-7", kind: .circle, rect: fixture.frame, elementRef: 7))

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
