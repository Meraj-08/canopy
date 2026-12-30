import CoreGraphics
import SwiftUI
import Testing
@testable import CanopyOverlay

struct ConversationBubbleTests {
    @Test func contextualAnswerReflowsAndRespectsTheWindowAfterMarkerLoss() throws {
        for display in [CGRect(x: -800, y: 500, width: 800, height: 600),
                        CGRect(x: 200, y: -900, width: 310, height: 900)] {
            let visible = display.insetBy(dx: 20, dy: 10)
            func placement(_ object: CGRect?) -> ConversationBubblePlacement? {
                .reply(display: display, visible: visible, safeTopInset: 44, window: display, reference: object)
            }
            for x in [visible.minX, visible.maxX - 80] {
                for y in [visible.minY, visible.maxY - 60] {
                    let marker = CGRect(x: x, y: y, width: 80, height: 60)
                    let layout = try #require(placement(marker))
                    for size in [CGSize(width: 160, height: 110), CGSize(width: 800, height: 1200)] {
                        let frame = try #require(layout.panelFrame(size: size))
                        #expect(visible.contains(frame))
                        #expect(frame.maxY <= display.maxY - 49)
                        #expect(!frame.intersects(marker))
                    }
                }
            }
            #expect(placement(display) == nil)
            #expect(placement(nil) == nil)
            #expect(placement(display.offsetBy(dx: 2000, dy: 0)) == nil)
            let unbound = ConversationBubblePlacement.reply(display: display, visible: visible,
                                                             safeTopInset: 44, window: nil, reference: nil)
            #expect(unbound != nil)
        }
    }

    @MainActor
    @Test func referenceRequiresOneCurrentMarkerForTheSameEntry() throws {
        let bounds = CGRect(x: -800, y: 500, width: 800, height: 600)
        let display = OverlayDisplay(id: 2, frame: bounds, visibleFrame: bounds, safeTop: 0)
        let state = OverlayRenderState()
        let now = ContinuousClock.now
        let entry = UUID()
        state.refresh(on: [display], primaryTop: 700,
                      axWindow: CGRect(x: -800, y: -400, width: 800, height: 600),
                      identity: UUID(), now: now, show: true, invalidateGuidance: {})
        let revision = try #require(state.beginGuidance(now: now))
        let rect = CGRect(x: 100, y: 120, width: 90, height: 70)
        let marker = ScreenAnnotation(kind: .circle, rect: rect, targetRevision: revision)
        state.publish([marker])
        state.bindReference(entry: entry, rect: rect)
        #expect(state.conversationReference(for: entry, now: now) == CGRect(x: -700, y: 910, width: 90, height: 70))
        #expect(state.conversationReference(for: UUID(), now: now) == nil)
        #expect(state.conversationReference(for: entry, now: now + .seconds(6)) == nil)
        state.publish([marker, ScreenAnnotation(kind: .circle, rect: rect, targetRevision: revision)])
        state.bindReference(entry: entry, rect: rect)
        #expect(state.conversationReference(for: entry, now: now) == nil)
        state.publish([marker])
        #expect(state.conversationReference(for: entry, now: now) == nil)
    }

    @MainActor
    @Test func annotationsWithUnmeasuredTextUseWindowFallback() throws {
        let bounds = CGRect(x: 0, y: 0, width: 800, height: 600)
        let display = OverlayDisplay(id: 1, frame: bounds, visibleFrame: bounds, safeTop: 0)
        let state = OverlayRenderState()
        let now = ContinuousClock.now
        let entry = UUID()
        state.refresh(on: [display], primaryTop: bounds.maxY, axWindow: bounds,
                      identity: UUID(), now: now, show: true, invalidateGuidance: {})
        let revision = try #require(state.beginGuidance(now: now))
        let note = "Choose the account you want to use"
        func check(_ kind: AnnotationKind, label: String? = nil, contextual: Bool, width: CGFloat = 40) {
            let anchor = CGRect(x: bounds.midX - width / 2, y: 280, width: width, height: 40)
            state.publish([ScreenAnnotation(kind: kind, rect: anchor, label: label, targetRevision: revision)])
            state.bindReference(entry: entry, rect: anchor)
            let reference = state.conversationReference(for: entry, now: now)
            let layout = ConversationBubblePlacement.reply(display: bounds, visible: bounds,
                                                           safeTopInset: 0, window: bounds, reference: reference)
            if contextual {
                #expect(reference == anchor && layout != nil)
            } else {
                #expect(reference == nil, "Unexpected contextual anchor for \(kind)")
                #expect(layout == nil)
            }
        }
        for kind in [AnnotationKind.card, .answer, .label] {
            check(kind, contextual: false, width: 60)
        }
        check(.callout, contextual: false)
        check(.callout, label: note, contextual: false)
        for kind in [AnnotationKind.step, .box, .ellipse, .stroke, .spotlight, .fieldOutline] {
            check(kind, contextual: true)
            check(kind, label: note, contextual: false)
        }
        check(.circle, label: note, contextual: true)
        check(.pen, label: note, contextual: true)
    }

    @Test func growingPanelKeepsItsAnchorClearOfTargetOnOffsetDisplay() throws {
        let display = CGRect(x: -1400, y: 420, width: 1400, height: 850)
        let visible = CGRect(x: -1340, y: 448, width: 1340, height: 822)
        let target = CGRect(x: -910, y: 850, width: 420, height: 420)
        let placement = try #require(ConversationBubblePlacement.resolve(
            display: display, visible: visible, safeTopInset: 37, target: target))
        let short = try #require(placement.panelFrame(size: CGSize(width: 190, height: 106)))
        let long = try #require(placement.panelFrame(size: CGSize(width: placement.bubbleSize.width, height: 280)))
        #expect(short.midX == long.midX)
        #expect(short.maxY == long.maxY)
        for frame in [short, long] {
            #expect(visible.contains(frame))
            #expect(frame.maxY <= display.maxY - 37)
            #expect(!frame.intersects(target))
        }
    }

    @Test func confinedDisplayAdaptsSizeAndDropsBubbleIfTargetFillsAvailableSpace() throws {
        let display = CGRect(x: 500, y: -700, width: 270, height: 440)
        let visible = display.insetBy(dx: 10, dy: 40)
        let otherScreenTarget = CGRect(x: -900, y: 200, width: 800, height: 600)
        let placement = try #require(ConversationBubblePlacement.resolve(
            display: display, visible: visible, safeTopInset: 24, target: otherScreenTarget))
        #expect(placement.bubbleSize.width < 328)
        let fitting = try #require(placement.panelFrame(size: CGSize(width: placement.bubbleSize.width, height: 110)))
        #expect(visible.contains(fitting))
        #expect(fitting.midX == display.midX)
        let oversized = try #require(placement.panelFrame(size: CGSize(width: 400, height: 900)))
        #expect(visible.contains(oversized))
        #expect(oversized.width == placement.bubbleSize.width)
        #expect(placement.panelFrame(size: CGSize(width: 100, height: CGFloat.infinity)) == nil)
        #expect(ConversationBubblePlacement.resolve(display: display, visible: visible,
                                                    safeTopInset: 24, target: visible) == nil)
        #expect(ConversationBubblePlacement.resolve(display: display, visible: .zero,
                                                    safeTopInset: 24, target: nil) == nil)
        #expect(ConversationBubblePlacement.resolve(display: display,
                                                    visible: CGRect(x: 900, y: 0, width: 500, height: 500),
                                                    safeTopInset: 24, target: nil) == nil)
    }

    @MainActor
    @Test func compactViewGrowsForMultilineTextWithinSizeBudget() throws {
        let maximum = CGSize(width: 238, height: 112)
        func render(_ text: String) throws -> CGImage {
            let bubble = ConversationBubble(text: text, maximumSize: maximum, open: {}, dismiss: {})
            let renderer = ImageRenderer(content: bubble.environment(\.colorScheme, .light))
            return try #require(renderer.cgImage)
        }
        let short = try render("First line")
        let multiline = try render("First line\nदूसरी पंक्ति\nThird line")
        let long = try render(String(repeating: "A longer line of the replacement reply.\n", count: 40))
        #expect(short.width < Int(maximum.width))
        #expect(multiline.height > short.height)
        #expect(long.height > multiline.height)
        #expect(long.width <= Int(maximum.width) && long.height <= Int(maximum.height))
    }

    @MainActor
    @Test func replyZoomReflowsPreviewAndFullTextInsideTheSameBounds() throws {
        let maximum = CGSize(width: 238, height: 112)
        func render(_ text: String, full: Bool, size: CGFloat) throws -> CGImage {
            let bubble = ConversationBubble(text: text, maximumSize: maximum,
                                            previewLines: full ? nil : 3, readingFullAnswer: full,
                                            open: {}, dismiss: {})
            return try #require(ImageRenderer(content: bubble.font(.system(size: size))).cgImage)
        }
        for full in [false, true] {
            let original = try render("Zoom", full: full, size: 12)
            let enlarged = try render("Zoom", full: full, size: 20)
            #expect(enlarged.height > original.height)
            let long = try render(String(repeating: "Second line दूसरी पंक्ति ", count: 48), full: full, size: 20)
            #expect(long.width <= Int(maximum.width))
            #expect(long.height <= Int(maximum.height))
        }
    }

    @MainActor
    @Test func existingOverlayReportsCurrentTargetInGlobalAppKitPointsAndClearsIt() {
        let screen = OverlayDisplay(id: 1, frame: CGRect(x: 0, y: 0, width: 800, height: 700),
            visibleFrame: CGRect(x: 0, y: 0, width: 800, height: 670), safeTop: 30)
        let secondary = OverlayDisplay(id: 2, frame: CGRect(x: -800, y: 500, width: 800, height: 600),
            visibleFrame: CGRect(x: -800, y: 500, width: 800, height: 575), safeTop: 25)
        let identity = UUID()
        var frame: CGRect? = CGRect(x: -640, y: -300, width: 320, height: 180)
        let controller = OverlayWindowController(
            target: { frame.map { (identity: identity, frame: $0) } },
            invalidateGuidance: {}, displays: { [screen, secondary] }, panel: BubbleTestPanel(),
            schedule: { _, _ in Task {} }
        )
        controller.show(on: nil)
        #expect(controller.activeDisplayID == secondary.id)
        #expect(controller.conversationTargetFrame == CGRect(x: -640, y: 820, width: 320, height: 180))
        frame = nil
        controller.refreshTarget()
        #expect(controller.conversationTargetFrame == nil)
        frame = CGRect(x: 80, y: 40, width: 160, height: 140)
        controller.refreshTarget()
        #expect(controller.conversationTargetFrame == CGRect(x: 80, y: 520, width: 160, height: 140))
        controller.stopAndClear(autoHide: false)
        #expect(controller.activeDisplayID == screen.id)
        controller.refreshTarget()
        #expect(controller.conversationTargetFrame == nil)
        controller.show(on: nil)
        #expect(controller.conversationTargetFrame != nil)
        controller.hide()
        #expect(controller.conversationTargetFrame == nil)
    }

    @Test func hiddenOverlayUsesTheSamePassiveSourceForPlacementAndTracking() throws {
        let display = CGRect(x: -800, y: 900, width: 800, height: 700)
        let overlayFrame = CGRect(x: -700, y: 950, width: 400, height: 400)
        let fullScreenAXFrame = CGRect(x: -800, y: -700, width: 800, height: 700)
        var passiveReads = 0
        func frame(for source: ConversationBubbleTargetSource) -> CGRect? {
            source.frame(primaryTop: 900) {
                passiveReads += 1
                return fullScreenAXFrame
            }
        }
        let shown = ConversationBubbleTargetSource(overlayFrame: overlayFrame, hasBoundTarget: true)
        #expect(!shown.tracksPassively)
        #expect(frame(for: shown) == overlayFrame)
        #expect(passiveReads == 0)

        let hidden = ConversationBubbleTargetSource(overlayFrame: nil, hasBoundTarget: true)
        #expect(hidden.tracksPassively)
        let target = try #require(frame(for: hidden))
        #expect(target == display)
        #expect(passiveReads == 1)
        #expect(ConversationBubblePlacement.resolve(display: display, visible: display,
                                                    safeTopInset: 0, target: target) == nil)

        let unbound = ConversationBubbleTargetSource(overlayFrame: nil, hasBoundTarget: false)
        #expect(!unbound.tracksPassively)
        #expect(frame(for: unbound) == nil)
        #expect(passiveReads == 1)
    }

    @MainActor
    @Test func passiveTrackingRelayoutsWhenTheSameWindowMovesResizesOrLeaves() async throws {
        let display = CGRect(x: 0, y: 0, width: 800, height: 700)
        let small = CGRect(x: 400, y: 200, width: 300, height: 400)
        let moved = small.offsetBy(dx: -180, dy: -100)
        let frames: [CGRect?] = [small, small, moved, display, nil]
        var reads = 0
        var placements: [ConversationBubblePlacement?] = []
        await ConversationBubbleTargetTracking.watch(read: {
            defer { reads += 1 }
            return frames[reads]
        }, changed: {
            let target = ConversationBubblePlacement.appKitTargetFrame(frames[reads - 1], primaryTop: display.maxY)
            placements.append(.resolve(display: display, visible: display, safeTopInset: 0, target: target))
        }, wait: {
            if reads == frames.count { throw CancellationError() }
        })

        #expect(reads == frames.count)
        try #require(placements.count == 4)
        #expect(placements[0] != nil && placements[1] != nil)
        #expect(placements[0] != placements[1])
        #expect(placements[2] == nil && placements[3] != nil)
    }
}

@MainActor
private final class BubbleTestPanel: OverlayPanel {
    var visible = false
    let capabilities = OverlayPanelCapabilities(
        ignoresMouseEvents: true, isNonActivating: true, canBecomeKey: false,
        canBecomeMain: false, hidesOnDeactivate: false
    )

    func present(frame: CGRect, orderFront: Bool, state: OverlayRenderState) { visible = true }
    func hide() { visible = false }
    func close() { hide() }
}
