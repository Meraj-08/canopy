import AppKit
import CanopyBrainClient
import Testing
@testable import Canopy

@MainActor
struct PipInteractionTests {
    @Test func passiveLayoutAndDismissedApprovalsNeverReplayFocus() {
        var request = PipFocusRequest()
        let passive = request.consume(reviewPending: false)
        #expect(!passive)
        request = PipFocusRequest(requested: true)
        let duringReview = request.consume(reviewPending: true)
        #expect(!duringReview)
        let afterReview = request.consume(reviewPending: false)
        #expect(!afterReview)
        request = PipFocusRequest(requested: true)
        let explicit = request.consume(reviewPending: false)
        #expect(explicit)
        let repeated = request.consume(reviewPending: false)
        #expect(!repeated)
    }

    @Test func hoverAndReturnedDragCannotActivateCloudOrHide() {
        for expanded in [false, true] {
            let editor = HUDEditor()
            var opens = 0
            var hides = 0
            var button = PipButton(editor: editor, expanded: expanded, compactActivity: !expanded,
                                   artwork: .init(phase: .working, level: nil, enlarged: false),
                                   status: "Working", stopsWork: true, toggle: { opens += 1 },
                                   openSetup: {}, hide: { hides += 1 })
            editor.hovering = true
            #expect(editor.showsHideButton(expanded: expanded))
            #expect(opens == 0 && hides == 0)
            #expect(button.hideLabel == "Hide and stop")
            editor.cloudPress.begin(.zero)
            editor.cloudPress.move(CGPoint(x: 5, y: 0))
            editor.cloudPress.move(.zero)
            button.clickCloud()
            button.clickHide()
            #expect(opens == 0 && hides == 0)
            editor.cloudPress.begin(.zero)
            editor.cloudPress.move(CGPoint(x: 1, y: 1))
            button.clickCloud()
            #expect(opens == 1 && hides == 0)
            button.clickHide()
            #expect(opens == 1 && hides == 1)
            button.stopsWork = false
            #expect(button.hideLabel == "Hide Assistant")
        }
    }

    @Test func captureFactsSurviveTaskAndReviewPriority() {
        for phase in [HUDActivity.working, .waiting, .guiding] {
            let title = PipDisclosure.title(phase: phase, mic: true, windowEnabled: true)
            #expect(title == phase.label.title + " · Mic on · Window capture requested")
            #expect(PipDisclosure.title(phase: phase, mic: false, windowEnabled: false) == phase.label.title)
        }
        #expect(PipDisclosure.title(phase: .sharing, mic: false, windowEnabled: true) == "Window capture requested")
        #expect(PipDisclosure.title(phase: .working, mic: false, windowEnabled: false,
                                    micRequested: true).hasSuffix("Mic requested"))
        #expect(PipDisclosure.title(phase: .finished, mic: false, windowEnabled: true,
                                    windowConfirmed: true).contains("Window capture active"))
        #expect(PipDisclosure.title(phase: .idle, mic: false, windowEnabled: false) != "Ready")
    }
}

@MainActor
struct PipCollapseTests {
    @Test func typedDraftSurvivesCollapseAndReopen() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        let notes = AppNotesReviewEditor()
        notes.selected = [UUID()]
        session.draft.load("Synthetic typed draft")
        session.pipDidCollapse(notes: notes)
        session.revalidatePipSuggestion()
        #expect(notes.selected.isEmpty)
        #expect(session.draft.text == "Synthetic typed draft")
        #expect(!session.pipHideStopsWork)
        session.nativeActionPending = true
        #expect(session.pipHideStopsWork)
    }

    @Test func invalidOrExpiredRecoveryCannotReappear() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        for expired in [false, true] {
            let now = ContinuousClock.now
            session.voiceDraftReview.offer(.scrollDown, now: now)
            let revealed = session.voiceDraftReview.reveal(now: now)
            let text = try #require(revealed)
            session.draft.load(text, voiceDerived: true)
            if expired {
                session.revalidatePipSuggestion(now: now.advanced(by: .seconds(21)))
            } else {
                // No current target binding. Disclosure must fail closed.
                session.pipDidCollapse(notes: AppNotesReviewEditor())
            }
            #expect(session.voiceDraftReview.stage == .idle)
            session.revalidatePipSuggestion()
            #expect(session.draft.text.isEmpty && !session.draft.reviewingVoice)
        }
    }
}
