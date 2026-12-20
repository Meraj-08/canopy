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
    }

    struct Snapshot {
        let window: AXUIElement
        let pid: pid_t
        let bundle: String
        let frame: CGRect
        let display: WindowDisplay?
        let focused: Bool?

        init(window: AXUIElement, pid: pid_t, bundle: String, frame: CGRect, context: Context? = nil) {
            self.window = window
            self.pid = pid
            self.bundle = bundle
            self.frame = frame
            display = context?.display(for: frame)
            focused = context?.focusedWindow.map { CFEqual($0, window) }
        }

        var valid: Bool {
            pid > 0 && !bundle.isEmpty && bundle != "*" && !frame.isInfinite &&
                frame.size.width > 0 && frame.size.height > 0 &&
                frame.minX.isFinite && frame.maxX.isFinite && frame.minY.isFinite && frame.maxY.isFinite
        }

        func identifies(_ other: Snapshot) -> Bool {
            pid == other.pid && bundle == other.bundle && CFEqual(window, other.window)
        }

        func sampled(in context: Context) -> Snapshot {
            Snapshot(window: window, pid: pid, bundle: bundle, frame: frame, context: context)
        }
    }

    struct Change {
        let before: Snapshot
        let after: Snapshot
        var original: CGRect { before.frame }
        var applied: CGRect { after.frame }

        init(before: Snapshot, after: Snapshot) {
            self.before = before
            self.after = after
        }

        // WindowPlacement reads both frames from the same validated AX handle.
        init(window: AXUIElement, pid: pid_t, bundle: String, original: CGRect, applied: CGRect) {
            before = Snapshot(window: window, pid: pid, bundle: bundle, frame: original)
            after = Snapshot(window: window, pid: pid, bundle: bundle, frame: applied)
        }
    }

    private let capacity: Int
    private let capture: @MainActor () -> Context
    private var start: Context?
    private var changes: [Change] = []
    private var selected: Int?
    private(set) var busy = false

    init(capacity: Int = 32, capture: @escaping @MainActor () -> Context = Context.current) {
        self.capacity = max(1, min(capacity, 32))
        self.capture = capture
    }

    func begin() -> Bool {
        guard !busy else { return false }
        busy = true
        selected = nil
        start = capture()
        return true
    }

    func finish() {
        start = nil
        selected = nil
        busy = false
    }

    func record(_ change: Change) {
        selected = nil
        let before = change.before, after = change.after
        guard before.valid, after.valid, before.identifies(after), before.frame != after.frame else { return }
        if let start {
            changes.append(Change(before: before.sampled(in: start), after: after.sampled(in: capture())))
        } else {
            changes.append(change)
        }
        if changes.count > capacity { changes.removeFirst() }
    }

    func pending(window: AXUIElement, pid: pid_t, bundle: String, frame: CGRect) -> Change? {
        selected = nil
        let current = Snapshot(window: window, pid: pid, bundle: bundle, frame: frame, context: start)
        // Select by identity first. Never search past a manual edit for an
        // older matching frame, or use placement's rounding tolerance here.
        guard current.valid, let index = changes.lastIndex(where: { $0.after.identifies(current) }) else { return nil }
        let change = changes[index]
        guard change.applied == frame, change.after.display == current.display else { return nil }
        if let start {
            guard let original = change.before.display, change.after.display != nil,
                  start.display(for: change.original) == original,
                  WindowDisplay.canRestore(change.original, displays: start.displays) else { return nil }
        } else if change.before.display != nil { return nil }
        selected = index
        return change
    }

    // Called only after WindowPlacement verifies the original frame by AX read-back.
    func restored() {
        guard let selected else { return }
        changes.remove(at: selected)
        self.selected = nil
    }
}
