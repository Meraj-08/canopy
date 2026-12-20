import CoreGraphics

enum AssistantPlacement {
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
