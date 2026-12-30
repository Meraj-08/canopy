import CanopyOverlay
import SwiftUI
import Testing
@testable import Canopy

struct AssistantPlacementTests {
    @MainActor
    @Test func expandedAnswerUsesMarkerDisplayUntilTheReferenceIsLost() throws {
        typealias Screen = AssistantPlacement.Screen
        let tall = Screen(frame: CGRect(x: -1200, y: -100, width: 1200, height: 1600),
                          visible: CGRect(x: -1200, y: -60, width: 1200, height: 1560), safeTop: 24)
        let laptop = Screen(frame: CGRect(x: 0, y: 0, width: 900, height: 600),
                            visible: CGRect(x: 0, y: 35, width: 900, height: 565), safeTop: 44)
        for (target, pointer) in [(tall, laptop), (laptop, tall)] {
            let marker = CGRect(x: target.frame.midX, y: target.frame.midY, width: 40, height: 40)
            let window = target.frame
            let screens = [laptop, tall]
            let before = AssistantPlacement.replyLayout(fallback: target, screens: screens, window: window, reference: marker)
            let moved = AssistantPlacement.replyLayout(fallback: pointer, screens: screens, window: window, reference: marker)
            #expect(moved.screen == target && moved.bubble == before.bubble)
            let placement = try #require(moved.bubble)
            let viewport = placement.bubbleSize(readingFullAnswer: true)
            let answer = ConversationBubble(text: String(repeating: "One more detail about the route.\n", count: 200),
                                            maximumSize: viewport, readingFullAnswer: true, open: {}, dismiss: {})
            let image = try #require(ImageRenderer(content: answer).cgImage)
            // The scroll viewport and its bottom action row must fit even at full height.
            #expect(image.height == Int(viewport.height))
            let required = CGSize(width: CGFloat(image.width), height: CGFloat(image.height) + 57 + 2)
            let available = moved.screen.available
            let fitted = CGSize(width: min(required.width, available.width), height: min(required.height, available.height))
            let panel = try #require(placement.panelFrame(size: fitted))
            #expect(panel.size == required)
            #expect(target.visible.contains(panel) && !panel.intersects(marker))
            let losses: [([Screen], CGRect?, CGRect?)] = [
                (screens, window, nil), ([pointer], window, marker), (screens, nil, marker)
            ]
            for (connected, remainingWindow, reference) in losses {
                let fallback = AssistantPlacement.replyLayout(fallback: pointer, screens: connected,
                                                               window: remainingWindow, reference: reference)
                #expect(fallback.screen == pointer)
                #expect(fallback.bubble == pointer.placement(window: remainingWindow, reference: nil))
            }
        }
    }

    @Test func expandedSizeFitsAboveDockAndBelowNotch() {
        let display = CGRect(x: -1000, y: 200, width: 1000, height: 640)
        let visible = CGRect(x: -920, y: 248, width: 920, height: 592)
        let size = AssistantPlacement.availableSize(display: display, visible: visible, safeTopInset: 37)
        let frame = AssistantPlacement.frame(size: size, display: display, visible: visible, safeTopInset: 37)
        #expect(frame.minX == visible.minX + 8 && frame.minY == visible.minY + 8)
        #expect(frame.midX == display.midX && frame.maxY == display.maxY - 42)
    }

    @Test func expandingAndContractingPreserveTopCenter() {
        let display = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let visible = CGRect(x: 0, y: 50, width: 1440, height: 826)
        for size in [CGSize(width: 72, height: 57), CGSize(width: 92, height: 79), CGSize(width: 446, height: 166)] {
            let frame = AssistantPlacement.frame(size: size, display: display, visible: visible, safeTopInset: 0)
            #expect(frame.size == size)
            #expect(frame.midX == 720)
            #expect(frame.maxY == 871)
        }
    }

    @Test func notchAndAsymmetricDockUseSafeTopAndPhysicalDisplayCenter() {
        let display = CGRect(x: -1728, y: 260, width: 1728, height: 1117)
        let visible = CGRect(x: -1648, y: 260, width: 1648, height: 1117)
        let frame = AssistantPlacement.frame(size: CGSize(width: 440, height: 180), display: display,
                                             visible: visible, safeTopInset: 37)
        #expect(frame.midX == -864)
        #expect(frame.maxY == 1335)
    }
}
