import AppKit
import ApplicationServices

/// Set and read back the exact observed AX window, without driving the system mouse.
enum WindowPlacement {
    static func destination(position: String, window: CGRect, workArea: CGRect) -> CGRect? {
        let half = workArea.width / 2
        let height = workArea.height / 2
        switch position {
        case "left": return CGRect(x: workArea.minX, y: workArea.minY, width: half, height: workArea.height)
        case "right": return CGRect(x: workArea.midX, y: workArea.minY, width: half, height: workArea.height)
        case "top left": return CGRect(x: workArea.minX, y: workArea.minY, width: half, height: height)
        case "top right": return CGRect(x: workArea.midX, y: workArea.minY, width: half, height: height)
        case "bottom left": return CGRect(x: workArea.minX, y: workArea.midY, width: half, height: height)
        case "bottom right": return CGRect(x: workArea.midX, y: workArea.midY, width: half, height: height)
        case "center":
            let width = min(window.width, workArea.width)
            let h = min(window.height, workArea.height)
            return CGRect(x: workArea.midX-width/2, y: workArea.midY-h/2, width: width, height: h)
        case "maximize": return workArea
        default: return nil
        }
    }

    static func matches(_ a: CGRect, _ b: CGRect) -> Bool {
        abs(a.minX-b.minX) <= 2 && abs(a.minY-b.minY) <= 2 &&
        abs(a.width-b.width) <= 2 && abs(a.height-b.height) <= 2
    }

    @MainActor static func matchesTarget(_ action: DesktopAction, bundle: String) -> Bool {
        guard ["move_window", "minimize", "maximize"].contains(action.kind),
              let name = action.kind == "move_window" ? action.args.app : action.args.target else { return false }
        return DesktopAppLauncher.applications[name.lowercased()] == bundle
    }

    @MainActor static func apply(
        _ action: DesktopAction, to window: AXUIElement, bundle: String, history: WindowHistory
    ) async -> DesktopResult {
        guard matchesTarget(action, bundle: bundle), !Task.isCancelled, history.begin() else {
            return .failure("Invalid or busy window target")
        }
        defer { history.finish() }
        var pid: pid_t = 0
        guard AXUIElementGetPid(window, &pid) == .success, pid > 0,
              NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundle,
              attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
              attribute(window, kAXModalAttribute) as? Bool != true,
              attribute(window, "AXFullScreen") as? Bool != true,
              attribute(window, kAXMinimizedAttribute) as? Bool != true else {
            return .failure("A visible non-modal application window is required")
        }
        if action.kind == "minimize" {
            guard settable(window, kAXMinimizedAttribute), !Task.isCancelled,
                  AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
            else { return .failure("Cannot minimize window") }
            for _ in 0..<15 {
                if Task.isCancelled { break }
                if attribute(window, kAXMinimizedAttribute) as? Bool == true {
                    return .success("AX minimized state matched")
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return .failure("Minimize effect unverified")
        }
        guard let frame = AXTreeCrawler.frameAttribute(window), !frame.isEmpty else {
            return .failure("Missing AX window geometry")
        }
        guard let (change, undo) = resolve(action, window: window, pid: pid, bundle: bundle,
                                           frame: frame, displays: WindowDisplay.current(), history: history) else {
            return .failure(action.args.position?.hasPrefix("undo") == true
                ? "Undo no longer matches the original placement. Check the window."
                : "Unsupported placement or off-screen frame")
        }
        let destination = undo ? change.original : change.applied
        if matches(frame, destination) {
            if undo { history.restored() }
            return .success("AX placement already matched")
        }
        let resizing = frame.size != destination.size
        guard settable(window, kAXPositionAttribute), !resizing || settable(window, kAXSizeAttribute),
              AXTreeCrawler.frameAttribute(window) == frame, !Task.isCancelled else {
            return .failure("Window changed or does not support the requested placement")
        }

        return await perform(change, from: frame, undo: undo, history: history,
                             displays: WindowDisplay.current,
                             write: { setFrame(window, from: frame, to: destination) },
                             read: { AXTreeCrawler.frameAttribute(window) })
    }

    @MainActor static func resolve(
        _ action: DesktopAction, window: AXUIElement, pid: pid_t, bundle: String,
        frame: CGRect, displays: [WindowDisplay], history: WindowHistory
    ) -> (change: WindowHistory.Change, undo: Bool)? {
        guard !action.id.isEmpty, matchesTarget(action, bundle: bundle), action.kind != "minimize" else { return nil }
        let position = action.kind == "maximize" ? "maximize" : action.args.position ?? ""
        if position.hasPrefix("undo") {
            guard let pending = history.pending(position: position, sessionID: action.permit?.sessionID,
                                                 window: window, pid: pid, bundle: bundle,
                                                 frame: frame, displays: displays) else { return nil }
            return (pending, true)
        }
        guard let source = WindowDisplay.containing(frame, displays: displays),
              let requested = WindowDisplay.destination(position, window: frame, displays: displays),
              let target = WindowDisplay.containing(requested, displays: displays) else { return nil }
        let change = WindowHistory.Change(placementID: action.id, sessionID: action.permit?.sessionID,
                                           window: window, pid: pid, bundle: bundle, original: frame,
                                           originalDisplay: source.id, applied: requested, appliedDisplay: target.id)
        return (change, false)
    }

    @MainActor static func perform(
        _ change: WindowHistory.Change, from frame: CGRect, undo: Bool, history: WindowHistory,
        displays: () -> [WindowDisplay], write: () -> Bool, read: () -> CGRect?
    ) async -> DesktopResult {
        let target = undo ? change.original : change.applied
        let targetID = undo ? change.originalDisplay : change.appliedDisplay
        let screens = displays()
        guard !Task.isCancelled,
              WindowDisplay.canRestore(change.original, on: change.originalDisplay, displays: screens),
              WindowDisplay.canRestore(change.applied, on: change.appliedDisplay, displays: screens)
        else { return .failure("Placement interrupted or displays changed") }

        // AX writes are sequential. Even a rejected write can leave a changed frame.
        let accepted = write()
        var observed = change
        if accepted {
            for _ in 0..<16 {
                if Task.isCancelled { break }
                if let actual = read(), matches(actual, target) {
                    let current = displays()
                    if WindowDisplay.canRestore(actual, on: targetID, displays: current), !Task.isCancelled {
                        if undo {
                            history.restored()
                            return .success("AX original window position and size restored")
                        }
                        // A matched destination alone cannot establish a usable inverse.
                        guard WindowDisplay.canRestore(change.original, on: change.originalDisplay, displays: current)
                        else { return .failure("Source display changed. Check the window frame.") }
                        observed.applied = actual
                        history.record(observed)
                        return .success("AX position and size matched")
                    }
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }

        // Never issue compensating writes after cancellation. Bind explicit undo
        // to fresh readback, preserving the original goal across a failed undo.
        let reason = Task.isCancelled ? "Placement interrupted" :
            (accepted ? "Placement unverified" : "Window rejected placement")
        guard let actual = read(), actual != frame,
              let display = WindowDisplay.containing(actual, displays: screens),
              display.id == change.originalDisplay || display.id == change.appliedDisplay
        else { return .failure("\(reason). Check the window frame.") }
        // The source display can disappear while AX applies a change on another screen.
        // Only advertise Undo when the same post-write snapshot supports both frames.
        let current = displays()
        guard WindowDisplay.canRestore(change.original, on: change.originalDisplay, displays: current),
              WindowDisplay.canRestore(actual, on: display.id, displays: current)
        else { return .failure("\(reason). Displays changed. Check the window frame.") }
        observed.applied = actual
        observed.appliedDisplay = display.id
        history.record(observed, replacingLast: undo)
        guard !Task.isCancelled else { return .failure("Placement interrupted. Check the window frame.") }
        return .partialPlacement("\(reason). Partial placement recorded for undo.")
    }

    private static func attribute(_ window: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, name as CFString, &value) == .success else { return nil }
        return value
    }

    private static func settable(_ window: AXUIElement, _ name: String) -> Bool {
        var canSet = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(window, name as CFString, &canSet) == .success && canSet.boolValue
    }

    // Shrink before moving and grow on the destination to avoid source display clamping.
    private static func setFrame(_ window: AXUIElement, from old: CGRect, to target: CGRect) -> Bool {
        func setSize(_ size: CGSize) -> Bool {
            var size = size
            guard !Task.isCancelled, let sizeValue = AXValueCreate(.cgSize, &size) else { return false }
            return AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue) == .success
        }
        var origin = target.origin
        guard let point = AXValueCreate(.cgPoint, &origin) else { return false }
        let intermediate = CGSize(width: min(old.width, target.width), height: min(old.height, target.height))
        if intermediate != old.size && !setSize(intermediate) { return false }
        guard !Task.isCancelled,
              AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, point) == .success else {
            return false
        }
        if intermediate != target.size {
            guard setSize(target.size), !Task.isCancelled else { return false }
            return AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, point) == .success
        }
        return true
    }
}
