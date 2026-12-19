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
        _ action: DesktopAction, to window: AXUIElement, bundle: String, history: WindowHistory,
        authority: LiveExecutionAuthority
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
                  window.set(kAXMinimizedAttribute, kCFBooleanTrue, authority: authority)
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
        let displays = WindowDisplay.current()
        let position = action.kind == "maximize" ? "maximize" : action.args.position ?? ""
        let destination: CGRect
        if position == "undo" {
            guard let change = history.pending(window: window, pid: pid, bundle: bundle, frame: frame),
                  WindowDisplay.canRestore(change.original, displays: displays) else {
                return .failure("Undo requires the same window, unchanged placement and original display")
            }
            destination = change.original
        } else {
            guard let requested = WindowDisplay.destination(position, window: frame, displays: displays) else {
                return .failure("Unsupported placement or off-screen frame")
            }
            destination = requested
        }
        if matches(frame, destination) { return .success("AX placement already matched") }
        let resizing = frame.size != destination.size
        guard settable(window, kAXPositionAttribute), !resizing || settable(window, kAXSizeAttribute),
              AXTreeCrawler.frameAttribute(window) == frame, !Task.isCancelled else {
            return .failure("Window changed or does not support the requested placement")
        }

        // Shrink before moving, grow on the destination display. A single large
        // resize on a smaller source monitor may be silently clamped by AppKit.
        guard setFrame(window, from: frame, to: destination, authority: authority) else {
            return .failure("Window rejected part of the placement. Check its frame.")
        }
        for _ in 0..<16 {
            guard !Task.isCancelled else { return .failure("Placement interrupted") }
            if let actual = AXTreeCrawler.frameAttribute(window), matches(actual, destination) {
                if position == "undo" {
                    history.restored()
                    return .success("AX original window position and size restored")
                }
                history.record(.init(window: window, pid: pid, bundle: bundle, original: frame, applied: actual))
                return .success("AX position and size matched")
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return .failure("Window constraints prevented exact placement. Check its frame.")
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

    private static func setFrame(_ window: AXUIElement, from old: CGRect, to target: CGRect,
                                 authority: LiveExecutionAuthority) -> Bool {
        func setSize(_ size: CGSize) -> Bool {
            var size = size
            guard !Task.isCancelled, let sizeValue = AXValueCreate(.cgSize, &size) else { return false }
            return window.set(kAXSizeAttribute, sizeValue, authority: authority)
        }
        var origin = target.origin
        guard let point = AXValueCreate(.cgPoint, &origin) else { return false }
        let intermediate = CGSize(width: min(old.width, target.width), height: min(old.height, target.height))
        if intermediate != old.size && !setSize(intermediate) { return false }
        guard !Task.isCancelled,
              window.set(kAXPositionAttribute, point, authority: authority) else {
            return false
        }
        if intermediate != target.size {
            guard setSize(target.size), !Task.isCancelled else { return false }
            return window.set(kAXPositionAttribute, point, authority: authority)
        }
        return true
    }
}
