import ApplicationServices
import Foundation

/// Private to one desktop executor. Keep the exact window handle, never a title or an ordinal.
@MainActor final class WindowHistory {
    struct Change {
        let placementID: String
        let sessionID: String?
        let window: AXUIElement
        let pid: pid_t
        let bundle: String
        let original: CGRect
        let originalDisplay: CGDirectDisplayID
        var applied: CGRect
        var appliedDisplay: CGDirectDisplayID
    }

    private var changes: [Change] = []
    private(set) var busy = false

    func begin() -> Bool {
        guard !busy else { return false }
        busy = true
        return true
    }

    func finish() { busy = false }

    func record(_ change: Change, replacingLast: Bool = false) {
        if replacingLast { restored() }
        changes.append(change)
        if changes.count > 32 { changes.removeFirst() }
    }

    func pending(position: String, sessionID: String?, window: AXUIElement, pid: pid_t,
                 bundle: String, frame: CGRect, displays: [WindowDisplay]) -> Change? {
        // A cancelled action may have pushed a local inverse before the brain
        // received its result. Never search below that entry or undo it by proxy.
        guard let last = changes.last, !last.placementID.isEmpty, last.sessionID == sessionID,
              position == "undo:\(last.placementID)", last.pid == pid, last.bundle == bundle,
              CFEqual(window, last.window), WindowPlacement.matches(frame, last.applied),
              WindowDisplay.canRestore(last.original, on: last.originalDisplay, displays: displays),
              WindowDisplay.canRestore(frame, on: last.appliedDisplay, displays: displays) else { return nil }
        return last
    }

    func restored() { _ = changes.popLast() }
}
