import ApplicationServices
import CoreGraphics

/// Whether a Drive write may use a referenced control that has not moved.
/// A miss at the midpoint means something else is in front. Menu items, rows,
/// and offscreen scroll targets are not hit targets, so a miss there is not covering.
enum ReferenceCovering {
    /// True when the first check must stop if the midpoint is not this control.
    /// A move at that point stays with `resolveMovedControl`, which already
    /// hit-tests. The last-moment `hold` does not use this exemption.
    /// Reviewed click and visual press hit-test the point they are about to use.
    static func needsMidpoint(
        drive: Bool,
        kind: String,
        role: String,
        frame: CGRect,
        windowFrame: CGRect?,
        boundsChanged: Bool
    ) -> Bool {
        guard drive, !boundsChanged, !reads.contains(kind), !hitTestedAtWrite.contains(kind) else { return false }
        guard frame.width > 0, frame.height > 0, frame.minX.isFinite, frame.minY.isFinite else { return false }
        if role == (kAXMenuItemRole as String) || role == (kAXMenuBarItemRole as String) { return false }
        if role == (kAXRowRole as String) { return false }
        if kind == "scroll", let windowFrame, midpointOutside(frame, window: windowFrame) { return false }
        return true
    }

    static func refusal(
        drive: Bool,
        kind: String,
        role: String,
        frame: CGRect,
        windowFrame: CGRect?,
        boundsChanged: Bool,
        midpointCovered: Bool
    ) -> String? {
        guard needsMidpoint(drive: drive, kind: kind, role: role, frame: frame,
                            windowFrame: windowFrame, boundsChanged: boundsChanged) else { return nil }
        return midpointCovered ? TargetRefusal.covered.message : nil
    }

    /// A closed menu command often publishes no position or size. Both reads use an
    /// empty list for that absence, so a missing frame is not a move. Any real
    /// rectangle, including a zero one, is four numbers and still compares exactly.
    /// Other roles keep a zero stand-in when the live frame is missing.
    static func boundsChanged(observed: [Double], current: CGRect?, role: String) -> Bool {
        let live: [Double]
        if let current {
            live = [Double(current.minX), Double(current.minY), Double(current.width), Double(current.height)]
        } else if role == (kAXMenuItemRole as String) || role == (kAXMenuBarItemRole as String) {
            live = []
        } else {
            live = [0, 0, 0, 0]
        }
        return observed != live
    }

    /// Last check before a write. A notice, or a move since validation, only refuses.
    /// It never authorizes. The offscreen scroll exemption applies only when the
    /// bar has not moved. A bounds change is not treated as already hit-tested.
    static func hold(
        stale: Bool,
        drive: Bool,
        kind: String,
        role: String,
        frame: CGRect,
        windowFrame: CGRect?,
        boundsChanged: Bool,
        midpointCovered: Bool
    ) -> DesktopResult? {
        if stale || boundsChanged { return .refused("Observed layout changed", refresh: true) }
        guard let message = refusal(drive: drive, kind: kind, role: role, frame: frame,
                                    windowFrame: windowFrame, boundsChanged: false,
                                    midpointCovered: midpointCovered) else { return nil }
        return .refused(message, refresh: true)
    }

    private static let reads: Set<String> = ["inspect", "verify"]
    /// These writes already require the system hit-test at their own point.
    private static let hitTestedAtWrite: Set<String> = [
        "reviewed_click", "reviewed_drag", "visual_click", "lesson_press"
    ]

    private static func midpointOutside(_ frame: CGRect, window: CGRect) -> Bool {
        !window.contains(CGPoint(x: frame.midX, y: frame.midY))
    }
}
