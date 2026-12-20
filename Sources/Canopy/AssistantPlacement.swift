import CoreGraphics

enum AssistantPlacement {
    static let topGap: CGFloat = 5

    static func frame(size: CGSize, display: CGRect, visible: CGRect, safeTopInset: CGFloat) -> CGRect {
        let top = min(visible.maxY, display.maxY - safeTopInset) - topGap
        return CGRect(x: display.midX - size.width / 2, y: top - size.height,
                      width: size.width, height: size.height)
    }
}
