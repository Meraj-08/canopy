import Foundation

/// Placement in display-local, top-left-origin points. The body is always
/// beside the highlighted control. Tight layouts may omit the body entirely.
struct GuidePipPlacement: Equatable {
    enum Side: CaseIterable {
        case left, right, below, above

        var outward: CGPoint {
            switch self {
            case .left: CGPoint(x: -1, y: 0)
            case .right: CGPoint(x: 1, y: 0)
            case .below: CGPoint(x: 0, y: 1)
            case .above: CGPoint(x: 0, y: -1)
            }
        }
    }

    static let bodySize = CGSize(width: 108, height: 64)
    static let safeMargin: CGFloat = 12

    let body: CGRect
    let pointerStart: CGPoint
    let pointerEnd: CGPoint
    let side: Side

    static func next(to target: CGRect, in visible: CGRect, bodySize: CGSize = GuidePipPlacement.bodySize) -> Self? {
        guard [target, visible].allSatisfy({ !$0.isEmpty && !$0.isInfinite && !$0.isNull &&
            $0.minX.isFinite && $0.minY.isFinite && $0.maxX.isFinite && $0.maxY.isFinite }),
              visible.width >= bodySize.width, visible.height >= bodySize.height else { return nil }
        let gap: CGFloat = 19
        guard visible.insetBy(dx: -safeMargin, dy: -safeMargin).intersects(target) else { return nil }
        let x = min(max(target.midX - bodySize.width / 2, visible.minX), visible.maxX - bodySize.width)
        let y = min(max(target.midY - bodySize.height / 2, visible.minY), visible.maxY - bodySize.height)

        let candidates = Side.allCases.compactMap { side -> Self? in
            let origin: CGPoint
            let start: CGPoint
            let end: CGPoint
            switch side {
            case .left:
                origin = CGPoint(x: target.minX - gap - bodySize.width, y: y)
                let baseline = min(max(target.midY, y + 8), y + bodySize.height - 8)
                start = CGPoint(x: target.minX - gap, y: baseline)
                end = CGPoint(x: target.minX - 5, y: target.midY)
            case .right:
                origin = CGPoint(x: target.maxX + gap, y: y)
                let baseline = min(max(target.midY, y + 8), y + bodySize.height - 8)
                start = CGPoint(x: target.maxX + gap, y: baseline)
                end = CGPoint(x: target.maxX + 5, y: target.midY)
            case .below:
                origin = CGPoint(x: x, y: target.maxY + gap)
                let center = min(max(target.midX, x + 8), x + bodySize.width - 8)
                start = CGPoint(x: center, y: target.maxY + gap)
                end = CGPoint(x: target.midX, y: target.maxY + 5)
            case .above:
                origin = CGPoint(x: x, y: target.minY - gap - bodySize.height)
                let center = min(max(target.midX, x + 8), x + bodySize.width - 8)
                start = CGPoint(x: center, y: target.minY - gap)
                end = CGPoint(x: target.midX, y: target.minY - 5)
            }
            let body = CGRect(origin: origin, size: bodySize)
            guard visible.contains(body) else { return nil }
            return Self(body: body, pointerStart: start, pointerEnd: end, side: side)
        }
        return candidates.min { lhs, rhs in
            let l = hypot(lhs.pointerStart.x - lhs.pointerEnd.x, lhs.pointerStart.y - lhs.pointerEnd.y)
            let r = hypot(rhs.pointerStart.x - rhs.pointerEnd.x, rhs.pointerStart.y - rhs.pointerEnd.y)
            return l < r
        }
    }
}
