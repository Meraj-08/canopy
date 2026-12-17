import AppKit
import ApplicationServices

/// Checks only the focused editable text area of the newly created draft.
/// No screenshot, clipboard, activation, or content returned to the caller.
enum DraftEditorReadback: Equatable {
    case matches, mismatch, unavailable

    static func compare(_ actual: String, expected: Data) -> Self {
        Data(actual.utf8) == expected ? .matches : .mismatch
    }

    static func read(pid: pid_t, document: URL, bytes: Data) -> Self {
        guard AXIsProcessTrusted(), !Task.isCancelled else { return .unavailable }
        let application = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(application, 0.25) == .success else { return .unavailable }
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))

        func attribute(_ node: AXUIElement, _ name: String) -> CFTypeRef? {
            var owner: pid_t = 0
            guard !Task.isCancelled, ContinuousClock.now < deadline,
                  AXUIElementGetPid(node, &owner) == .success, owner == pid else { return nil }
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, name as CFString, &raw) == .success else { return nil }
            return raw
        }

        func link(_ node: AXUIElement, _ name: String) -> AXUIElement? {
            guard let raw = attribute(node, name), CFGetTypeID(raw) == AXUIElementGetTypeID() else { return nil }
            let node = raw as! AXUIElement
            return node
        }

        func intendedWindow() -> AXUIElement? {
            guard attribute(application, kAXFrontmostAttribute) as? Bool == true,
                  let window = link(application, kAXFocusedWindowAttribute),
                  attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
                  attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                  attribute(window, kAXModalAttribute) as? Bool == false,
                  attribute(window, kAXMinimizedAttribute) as? Bool == false,
                  let location = attribute(window, kAXDocumentAttribute) as? String,
                  let url = URL(string: location), url.isFileURL,
                  url.resolvingSymlinksInPath().path == document.resolvingSymlinksInPath().path
            else { return nil }
            if let sheets = attribute(window, "AXSheets"),
               (sheets as? [AXUIElement])?.isEmpty != true { return nil }
            return window
        }

        func editor(in window: AXUIElement) -> AXUIElement? {
            guard let area = link(application, kAXFocusedUIElementAttribute),
                  attribute(area, kAXRoleAttribute) as? String == kAXTextAreaRole,
                  attribute(area, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                  attribute(area, "AXProtectedContent") as? Bool != true,
                  let owner = link(area, kAXWindowAttribute), CFEqual(owner, window)
            else { return nil }
            var parent = area
            var scrollArea = false
            for _ in 0..<12 {
                guard let next = link(parent, kAXParentAttribute) else { return nil }
                if CFEqual(next, window) { return scrollArea ? area : nil }
                switch attribute(next, kAXRoleAttribute) as? String {
                case kAXScrollAreaRole: scrollArea = true
                case kAXGroupRole, kAXSplitGroupRole: break
                default: return nil
                }
                parent = next
            }
            return nil
        }

        guard let window = intendedWindow(), let area = editor(in: window),
              let count = attribute(area, kAXNumberOfCharactersAttribute) as? Int, count >= 0
        else { return .unavailable }

        func sameTarget() -> Bool {
            guard let current = intendedWindow(), CFEqual(current, window),
                  let currentEditor = editor(in: current), CFEqual(currentEditor, area),
                  attribute(currentEditor, kAXNumberOfCharactersAttribute) as? Int == count
            else { return false }
            return true
        }

        let expectedCount = String(decoding: bytes, as: UTF8.self).utf16.count
        guard count == expectedCount else { return sameTarget() ? .mismatch : .unavailable }
        var range = CFRange(location: 0, length: expectedCount)
        guard expectedCount > 0, expectedCount <= 65_536,
              let parameter = AXValueCreate(.cfRange, &range),
              !Task.isCancelled, ContinuousClock.now < deadline else { return .unavailable }
        var raw: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            area, kAXStringForRangeParameterizedAttribute as CFString, parameter, &raw
        ) == .success, let actual = raw as? String, sameTarget() else { return .unavailable }
        return compare(actual, expected: bytes)
    }
}
