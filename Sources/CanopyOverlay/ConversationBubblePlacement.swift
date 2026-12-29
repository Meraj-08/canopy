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
    private var reference: CGRect? = nil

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

    /// Prefer the side with the most reading width. Vertical space is shared
    /// by the cloud and answer, so keep the entire panel clear as it grows.
    package static func reply(display: CGRect, visible: CGRect, safeTopInset: CGFloat,
                              window: CGRect?, reference: CGRect?) -> Self? {
        guard let object = reference, usable(object), display.contains(object),
              visible.intersects(object), let window, usable(window), window.contains(object) else {
            return resolve(display: display, visible: visible, safeTopInset: safeTopInset, target: window)
                ?? resolve(display: display, visible: visible, safeTopInset: safeTopInset, target: nil)
        }
        guard let safe = resolve(display: display, visible: visible, safeTopInset: safeTopInset, target: nil) else { return nil }
        let bounds = display.intersection(visible)
        let left = bounds.minX + 8, right = bounds.maxX - 8
        let gap: CGFloat = 12
        let width = min(preferredWidth, max(right - object.maxX - gap, object.minX - left - gap)).rounded(.down)
        if width >= minimumWidth {
            let x = right - object.maxX - gap >= width ? object.maxX + gap : object.minX - gap - width
            return Self(region: CGRect(x: x, y: safe.region.minY, width: width, height: safe.region.height),
                        reference: object)
        }
        let above = safe.region.maxY - object.maxY - gap
        let below = object.minY - gap - safe.region.minY
        let height = max(above, below)
        guard height >= chromeHeight + minimumBubbleHeight else { return nil }
        let x = min(max(left, object.midX - safe.region.width / 2), right - safe.region.width)
        let y = above > below ? object.maxY + gap : safe.region.minY
        return Self(region: CGRect(x: x, y: y, width: safe.region.width, height: height), reference: object)
    }

    package func panelFrame(size: CGSize) -> CGRect? {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return nil }
        let width = min(size.width, region.width)
        let height = min(size.height, region.height)
        var x = region.midX - width / 2
        var y = region.maxY - height
        if let object = reference {
            if region.minX >= object.maxX || region.maxX <= object.minX {
                x = region.minX >= object.maxX ? region.minX : region.maxX - width
                y = min(y, max(region.minY, object.midY + Self.chromeHeight - height))
            } else {
                x = min(max(region.minX, object.midX - width / 2), region.maxX - width)
                if region.minY >= object.maxY { y = region.minY }
            }
        }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    private static func usable(_ rect: CGRect) -> Bool {
        !rect.isNull && rect.origin.x.isFinite && rect.origin.y.isFinite
            && rect.size.width.isFinite && rect.size.height.isFinite
            && rect.maxX.isFinite && rect.maxY.isFinite && rect.size.width > 0 && rect.size.height > 0
    }
}
