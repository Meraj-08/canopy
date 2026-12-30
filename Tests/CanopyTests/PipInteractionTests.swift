import AppKit
import CanopyBrainClient
import CanopyOverlay
import Testing
@testable import Canopy

@MainActor
struct PipInteractionTests {
    @Test func zoomKeysAreBoundedAndLeaveOtherCommandsAlone() {
        #expect(PipTextZoom.shortcut("=", modifiers: .command) == .larger)
        #expect(PipTextZoom.shortcut("+", modifiers: [.command, .shift]) == .larger)
        #expect(PipTextZoom.shortcut("-", modifiers: .command) == .smaller)
        #expect(PipTextZoom.shortcut("0", modifiers: .command) == .reset)
        #expect(PipTextZoom.shortcut("=", modifiers: []) == nil)
        #expect(PipTextZoom.shortcut("+", modifiers: [.control, .option, .command]) == nil)
        #expect(PipTextZoom.shortcut(".", modifiers: .command) == nil)
        var zoom = PipTextZoom()
        for _ in 0..<10 { zoom.apply(.larger) }
        #expect(zoom.extraPoints == 8)
        zoom.apply(.smaller)
        #expect(zoom.extraPoints == 6)
        zoom.apply(.reset)
        zoom.apply(.smaller)
        #expect(zoom.extraPoints == 0)
    }

    @Test func screenOnlyStopRevokesCaptureWithoutDiscardingTypedDraft() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.draft.load("Synthetic draft")
        session.screenCaptureEnabled = true
        let generation = session.screenGeneration
        #expect(session.pipScreenOnly && session.pipHideStopsWork)
        #expect(session.pipStopLabel == "Stop sharing")
        session.stopPipMedia()
        session.stopPipMedia()
        #expect(session.screenGeneration == generation + 1)
        #expect(!session.liveEnabled)
        #expect(session.draft.text == "Synthetic draft")
    }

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
                                   openSettings: {}, hide: { hides += 1 })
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

    @Test(arguments: [false, true], [false, true])
    func pendingMicAndScreenStayIndependent(mic: Bool, screen: Bool) {
        let status = HUDPresentation.resolve(companion: CompanionModel(), requesting: mic,
                                             sharingRequested: screen)
        #expect(status.microphone == (mic ? .requested : .off))
        #expect(status.screen == (screen ? .requested : .off))
        #expect(status.canStop == (mic || screen))
        #expect(status.accessibilityValue == (status.compactLabel?.title ?? "Ready"))
        if mic && screen {
            #expect(status.accessibilityValue == "Mic requested · Window capture requested")
            #expect(status.startupAwareTitle == "Connecting… · Mic off · Window capture requested")
            let sharing = HUDPresentation.resolve(companion: CompanionModel(), sharing: true, requesting: true)
            #expect(sharing.startupAwareTitle == "Connecting… · Mic off · Window capture active")
        } else if screen {
            #expect(status.accessibilityValue == "Window capture requested")
        } else if mic {
            #expect(status.accessibilityValue == "Mic requested")
        } else {
            #expect(status.accessibilityValue == "Ready")
        }
    }
}

@MainActor
struct PipCollapseTests {
    @Test func returnedDragCannotHideAndExplicitHidePreservesTypedDraft() throws {
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
        let session = LiveSessionController(defaults: defaults, foreground: { nil })
        session.setHUDVisible(true)
        session.draft.load("Keep this typed request")
        let editor = HUDEditor()
        editor.textZoom.apply(.larger)
        let button = PipButton(editor: editor, expanded: true, compactActivity: false,
                               artwork: .init(phase: .idle, level: nil, enlarged: false),
                               status: nil, toggle: {}, openSettings: {}, hide: {
            session.setHUDVisible(false)
            editor.panelDidHide()
        })
        editor.cloudPress.begin(.zero)
        editor.cloudPress.move(CGPoint(x: 0, y: 8))
        editor.cloudPress.move(.zero)
        button.clickHide()
        #expect(session.hudVisible == true)
        editor.cloudPress.begin(.zero)
        button.clickHide()
        #expect(session.hudVisible == false)
        session.setHUDVisible(true)
        #expect(session.draft.text == "Keep this typed request")
        #expect(editor.textZoom.extraPoints == 2)
    }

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
