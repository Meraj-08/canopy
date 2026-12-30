import CanopyOverlay
import CoreGraphics

enum AssistantPlacement {
    struct Screen: Equatable {
        let frame: CGRect
        let visible: CGRect
        let safeTop: CGFloat

        var available: CGSize {
            AssistantPlacement.availableSize(display: frame, visible: visible, safeTopInset: safeTop)
        }

        func placement(window: CGRect?, reference: CGRect?) -> ConversationBubblePlacement? {
            .reply(display: frame, visible: visible, safeTopInset: safeTop, window: window, reference: reference)
        }
    }

    static func replyLayout(fallback: Screen, screens: [Screen], window: CGRect?, reference: CGRect?)
        -> (screen: Screen, bubble: ConversationBubblePlacement?) {
        // Keep the host and the full-answer scroll viewport on the same display.
        guard let reference, !reference.isEmpty, window?.contains(reference) == true,
              let screen = screens.first(where: { $0.frame.contains(reference) && $0.visible.intersects(reference) })
        else { return (fallback, fallback.placement(window: window, reference: nil)) }
        return (screen, screen.placement(window: window, reference: reference))
    }

    static let topGap: CGFloat = 5

    static func availableSize(display: CGRect, visible: CGRect, safeTopInset: CGFloat) -> CGSize {
        let top = frame(size: .zero, display: display, visible: visible, safeTopInset: safeTopInset).maxY
        let halfWidth = min(display.midX - visible.minX, visible.maxX - display.midX)
        return CGSize(width: max(0, 2 * (halfWidth - 8)), height: max(0, top - visible.minY - 8))
    }

    static func frame(size: CGSize, display: CGRect, visible: CGRect, safeTopInset: CGFloat) -> CGRect {
        let top = min(visible.maxY, display.maxY - safeTopInset) - topGap
        return CGRect(x: display.midX - size.width / 2, y: top - size.height,
                      width: size.width, height: size.height)
    }
}
