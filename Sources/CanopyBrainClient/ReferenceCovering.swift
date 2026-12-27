import ApplicationServices
import CoreGraphics

/// Whether a Drive write may use a referenced control that has not moved.
/// A miss at the midpoint means something else is in front. Menu items, rows,
/// and offscreen scroll targets are not hit targets, so a miss there is not covering.
enum ReferenceCovering {
    /// True when the write must stop if the midpoint is not this control.
    /// A moved referenced control stays with `resolveMovedControl`, which already
    /// hit-tests. An unnamed scrollbar never takes that path, so a move does not
    /// skip its current on-screen midpoint. Reviewed click and visual press
    /// hit-test the point they are about to use.
    static func needsMidpoint(
        drive: Bool,
        kind: String,
        role: String,
        frame: CGRect,
        windowFrame: CGRect?,
        boundsChanged: Bool
    ) -> Bool {
        guard drive, !reads.contains(kind), !hitTestedAtWrite.contains(kind) else { return false }
        if boundsChanged, kind != "scroll" { return false }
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

    /// Last check before a write. A notice or a cover only refuses; it never authorizes.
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
        if stale { return .refused("Observed layout changed", refresh: true) }
        guard let message = refusal(drive: drive, kind: kind, role: role, frame: frame,
                                    windowFrame: windowFrame, boundsChanged: boundsChanged,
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
