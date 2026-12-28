import AppKit
import ApplicationServices

/// Private to one executor. AX handles, never titles or window ordinals, identify windows.
@MainActor final class WindowHistory {
    struct Context {
        let displays: [WindowDisplay]
        let focusedWindow: AXUIElement?

        @MainActor static func current() -> Self {
            let displays = WindowDisplay.current()
            var focused: AXUIElement?
            if AXIsProcessTrusted(), let process = NSWorkspace.shared.frontmostApplication {
                let app = AXUIElementCreateApplication(process.processIdentifier)
                if AXUIElementSetMessagingTimeout(app, 0.1) == .success {
                    focused = app.element(kAXFocusedWindowAttribute)
                }
            }
            return Self(displays: displays, focusedWindow: focused)
        }

        func display(for frame: CGRect) -> WindowDisplay? {
            guard case .resolved(let display, _) = WindowDisplay.resolveDisplay(containing: frame, in: displays)
            else { return nil }
            return display
        }

        func hasDisplays(_ other: Context) -> Bool {
            displays.count == other.displays.count && displays.allSatisfy { other.displays.contains($0) }
        }
    }

    struct Snapshot {
        let window: AXUIElement
        let pid: pid_t
        let bundle: String
        let frame: CGRect
        let launchedAt: Date?
        let windowID: UInt32?
        let display: WindowDisplay?
        let focused: Bool?

        init(window: AXUIElement, pid: pid_t, bundle: String, frame: CGRect,
             launchedAt: Date? = nil, windowID: UInt32? = nil, context: Context? = nil) {
            self.window = window
            self.pid = pid
            self.bundle = bundle
            self.frame = frame
            self.launchedAt = launchedAt
            self.windowID = windowID
            display = context?.display(for: frame)
            focused = context?.focusedWindow.map { CFEqual($0, window) }
        }

        var valid: Bool {
            pid > 0 && !bundle.isEmpty && bundle != "*" && !frame.isInfinite &&
                frame.size.width > 0 && frame.size.height > 0 &&
                frame.minX.isFinite && frame.maxX.isFinite && frame.minY.isFinite && frame.maxY.isFinite
        }

        func identifies(_ other: Snapshot) -> Bool {
            pid == other.pid && bundle == other.bundle && launchedAt == other.launchedAt && windowID == other.windowID &&
                CFEqual(window, other.window)
        }

        func sampled(in context: Context) -> Snapshot {
            Snapshot(window: window, pid: pid, bundle: bundle, frame: frame,
                     launchedAt: launchedAt, windowID: windowID, context: context)
        }
    }

    struct Change {
        let identity = UUID()
        let originID: String
        let sessionID: String
        let before: Snapshot
        let after: Snapshot
        let context: Context?
        var original: CGRect { before.frame }
        var applied: CGRect { after.frame }

        init(originID: String, sessionID: String, before: Snapshot, after: Snapshot,
             context: Context? = nil) {
            self.originID = originID
            self.sessionID = sessionID
            self.before = before
            self.after = after
            self.context = context
        }

        // WindowPlacement reads both frames from the same validated AX handle.
        init(originID: String, sessionID: String, window: AXUIElement, pid: pid_t, bundle: String,
             original: CGRect, applied: CGRect, launchedAt: Date? = nil, windowID: UInt32? = nil) {
            self.init(
                originID: originID,
                sessionID: sessionID,
                before: Snapshot(window: window, pid: pid, bundle: bundle, frame: original,
                                 launchedAt: launchedAt, windowID: windowID),
                after: Snapshot(window: window, pid: pid, bundle: bundle, frame: applied,
                                launchedAt: launchedAt, windowID: windowID)
            )
        }
    }

    private let capacity: Int
    private let capture: @MainActor () -> Context
    private let readDisplays: @MainActor () -> [WindowDisplay]
    private var start: Context?
    var initialDisplays: [WindowDisplay] { start?.displays ?? [] }
    private(set) var displayChanged = false
    private var changes: [Change] = []
    private var selected = false
    private var restoredCommand: String?
    private(set) var busy = false
    var hasRecordedPlacement: Bool { !changes.isEmpty }

    init(capacity: Int = 32, capture: (@MainActor () -> Context)? = nil) {
        self.capacity = max(1, min(capacity, 32))
        self.capture = capture ?? Context.current
        // Do not query the focused AX window between individual frame writes.
        if let capture {
            readDisplays = { capture().displays }
        } else {
            readDisplays = {
                let displays = WindowDisplay.current()
                // AppKit may still list a screen until its next notification.
                return displays.allSatisfy { $0.id != 0 && CGDisplayIsActive($0.id) != 0 } ? displays : []
            }
        }
    }

    func undoEntry(for target: DesktopTarget) -> Change? {
        guard !busy, restoredCommand == nil, let change = changes.last,
              let window = target.window, change.after.pid == target.pid,
              change.after.bundle == target.bundle, CFEqual(window, change.after.window),
              change.after.launchedAt != nil, change.after.windowID != nil,
              change.context != nil else { return nil }
        return change
    }

    func begin() -> Bool {
        guard !busy, restoredCommand == nil else { return false }
        busy = true
        selected = false
        displayChanged = false
        start = capture()
        return true
    }

    func finish() {
        start = nil
        selected = false
        busy = false
    }

    @discardableResult
    func record(_ change: Change) -> Bool {
        selected = false
        let before = change.before, after = change.after
        guard !change.originID.isEmpty, !change.sessionID.isEmpty, before.valid, after.valid, before.identifies(after),
              before.frame != after.frame else { return false }
        if let start {
            let end = capture()
            guard checkDisplays(end.displays), start.display(for: before.frame) != nil,
                  end.display(for: after.frame) != nil,
                  WindowDisplay.canRestore(before.frame, displays: start.displays) else { return false }
            changes.append(Change(originID: change.originID, sessionID: change.sessionID, before: before.sampled(in: start),
                                  after: after.sampled(in: end), context: end))
        } else {
            changes.append(change)
        }
        if changes.count > capacity { changes.removeFirst() }
        return true
    }

    func pending(originID: String?, sessionID: String, window: AXUIElement, pid: pid_t, bundle: String,
                 frame: CGRect, launchedAt: Date? = nil, windowID: UInt32? = nil) -> Change? {
        selected = false
        let current = Snapshot(window: window, pid: pid, bundle: bundle, frame: frame,
                               launchedAt: launchedAt, windowID: windowID, context: start)
        guard let originID, let change = changes.last, change.originID == originID, change.sessionID == sessionID,
              current.valid, change.after.identifies(current),
              change.applied == frame, change.after.display == current.display else { return nil }
        if let start {
            guard let context = change.context, start.hasDisplays(context),
                  let original = change.before.display, change.after.display != nil,
                  start.display(for: change.original) == original,
                  WindowDisplay.canRestore(change.original, displays: start.displays) else { return nil }
        } else if change.before.display != nil { return nil }
        selected = true
        return change
    }

    func invalidate() {
        restoredCommand = nil
        changes.removeAll()
        selected = false
    }

    func displaysUnchanged() -> Bool {
        checkDisplays(readDisplays())
    }

    private func checkDisplays(_ current: [WindowDisplay]) -> Bool {
        guard let start, !displayChanged else { return false }
        guard !current.isEmpty, start.hasDisplays(Context(displays: current, focusedWindow: nil)) else {
            displayChanged = true
            invalidate()
            return false
        }
        return true
    }

    // The AX readback precedes endCommand's final Stop check. Hold the selected
    // entry until that same command settles, even across finish().
    func verifyRestore(_ action: DesktopAction, sessionID: String, actual: CGRect,
                       windowID: UInt32, authority: LiveExecutionAuthority) -> DesktopResult {
        guard busy, selected, restoredCommand == nil, let change = changes.last,
              change.originID == action.args.value, change.sessionID == sessionID,
              change.original == actual, change.before.windowID == windowID,
              displaysUnchanged(), let revision = authority.activeRevision,
              authority.allowsCommittedWrite(revision: revision, commandID: action.id) else {
            invalidate()
            return .failure("Restored window or command could not be verified.")
        }
        restoredCommand = action.id
        return .success("AX original window position and size restored")
    }

    func settleRestore(_ action: DesktopAction, sessionID: String, result: DesktopResult) -> DesktopResult {
        if result.dispatchCertainty == .notSent && restoredCommand == nil { return result }
        guard result.ok, result.verified, result.dispatchCertainty == .observedEffect,
              result.evidence == "AX original window position and size restored",
              restoredCommand == action.id, let change = changes.last,
              change.originID == action.args.value, change.sessionID == sessionID else {
            invalidate()
            return .failure("Undo could not be confirmed. Check the window.")
        }
        restoredCommand = nil
        changes.removeLast()
        return result
    }

    // Called only after WindowPlacement verifies the original frame by AX read-back.
    func restored() {
        guard selected else { return }
        changes.removeLast()
        selected = false
    }
}
