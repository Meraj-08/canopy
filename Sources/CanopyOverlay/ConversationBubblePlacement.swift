import CoreGraphics

/// AppKit global points. The entire interactive panel must fit clear of the
/// target, including the transparent space around the mascot.
package struct ConversationBubblePlacement: Equatable {
    private static let preferredWidth: CGFloat = 328
    private static let minimumWidth: CGFloat = 208
    private static let chromeHeight: CGFloat = 144
    private static let minimumBubbleHeight: CGFloat = 54
    private static let preferredBubbleHeight: CGFloat = 146

    private let region: CGRect

    package var bubbleSize: CGSize { bubbleSize(readingFullAnswer: false) }

    package func bubbleSize(readingFullAnswer: Bool) -> CGSize {
        let available = region.height - Self.chromeHeight
        let height = readingFullAnswer ? available : min(Self.preferredBubbleHeight, available)
        return CGSize(width: region.width, height: height.rounded(.down))
    }

    package static func appKitTargetFrame(_ axFrame: CGRect?, primaryTop: CGFloat?) -> CGRect? {
        OverlayPlacement.cocoaFrame(axFrame, primaryTop: primaryTop)
    }

    package static func resolve(display: CGRect, visible: CGRect, safeTopInset: CGFloat,
                                target: CGRect?) -> Self? {
        guard usable(display), usable(visible), safeTopInset.isFinite else { return nil }
        let safeFrame = display.intersection(visible)
        guard usable(safeFrame) else { return nil }
        let top = min(safeFrame.maxY, display.maxY - max(0, safeTopInset)) - 5
        let bounds = CGRect(x: safeFrame.minX + 8, y: safeFrame.minY + 8,
                            width: safeFrame.width - 16, height: top - safeFrame.minY - 8)
        guard usable(bounds) else { return nil }

        var regions = [bounds]
        if let target, usable(target) {
            let blocked = bounds.intersection(target.insetBy(dx: -8, dy: -8))
            if !blocked.isEmpty {
                regions = [
                    CGRect(x: bounds.minX, y: blocked.maxY, width: bounds.width, height: bounds.maxY - blocked.maxY),
                    CGRect(x: bounds.minX, y: bounds.minY, width: blocked.minX - bounds.minX, height: bounds.height),
                    CGRect(x: blocked.maxX, y: bounds.minY, width: bounds.maxX - blocked.maxX, height: bounds.height),
                    CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: blocked.minY - bounds.minY)
                ]
            }
        }
        return regions.compactMap { region -> Self? in
            guard region.width >= minimumWidth, region.height >= chromeHeight + minimumBubbleHeight else { return nil }
            let width = min(preferredWidth, region.width).rounded(.down)
            let center = min(max(display.midX, region.minX + width / 2), region.maxX - width / 2)
            return Self(region: CGRect(x: center - width / 2, y: region.minY, width: width, height: region.height))
        }.min {
            let lhs = abs($0.region.midX - display.midX) + (top - $0.region.maxY)
            let rhs = abs($1.region.midX - display.midX) + (top - $1.region.maxY)
            return lhs < rhs
        }
    }

    package func panelFrame(size: CGSize) -> CGRect? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let width = min(size.width, region.width)
        let height = min(size.height, region.height)
        return CGRect(x: region.midX - width / 2, y: region.maxY - height, width: width, height: height)
    }

    private static func usable(_ rect: CGRect) -> Bool {
        !rect.isNull && rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.maxX.isFinite && rect.maxY.isFinite && rect.size.width > 0 && rect.size.height > 0
    }
}
