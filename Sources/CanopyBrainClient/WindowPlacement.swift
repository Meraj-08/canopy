import AppKit
import ApplicationServices

/// A window can move only inside the work area containing its center. AppKit
/// uses a lower-left origin while Accessibility's origin is upper-left.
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

    @MainActor static func apply(_ action: DesktopAction, to window: AXUIElement, bundle: String) async -> DesktopResult {
        guard matchesTarget(action, bundle: bundle), !Task.isCancelled else { return .failure("Named app does not own the selected window") }
        if action.kind == "minimize" {
            guard AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
            else { return .failure("Cannot minimize window") }
            for _ in 0..<15 {
                if Task.isCancelled { break }
                var value: CFTypeRef?
                if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &value) == .success,
                   value as? Bool == true { return .success("AX minimized state matched") }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return .failure("Minimize effect unverified")
        }
        guard let frame = AXTreeCrawler.frameAttribute(window), !frame.isEmpty,
              let primary = NSScreen.screens.first else { return .failure("Missing screen geometry") }
        let center = CGPoint(x: frame.midX, y: primary.frame.maxY - frame.midY)
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(center) }) else {
            return .failure("Window center is outside all displays")
        }
        let visible = screen.visibleFrame
        let area = CGRect(x: visible.minX, y: primary.frame.maxY - visible.maxY, width: visible.width, height: visible.height)
        let position = action.kind == "maximize" ? "maximize" : action.args.position ?? ""
        guard let target = destination(position: position, window: frame, workArea: area) else {
            return .failure("Unknown placement")
        }
        if matches(frame, target) { return .success("AX placement already matched") }
        var size = target.size
        var origin = target.origin
        var canResize = DarwinBoolean(false)
        var canMove = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(window, kAXPositionAttribute as CFString, &canMove) == .success,
              AXUIElementIsAttributeSettable(window, kAXSizeAttribute as CFString, &canResize) == .success,
              canMove.boolValue, canResize.boolValue, !Task.isCancelled else {
            return .failure("Window does not support resizing and movement")
        }
        guard let sizeValue = AXValueCreate(.cgSize, &size), let pointValue = AXValueCreate(.cgPoint, &origin),
              AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue) == .success,
              AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, pointValue) == .success
        else { return .failure("Window constraints prevented complete placement. Check the window.") }
        for _ in 0..<15 {
            if Task.isCancelled { break }
            if let current = AXTreeCrawler.frameAttribute(window), matches(current, target) {
                return .success("AX position and size matched")
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return .failure("AX position or size did not match")
    }
}
