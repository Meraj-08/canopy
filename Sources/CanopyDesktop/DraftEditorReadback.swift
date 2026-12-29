import ApplicationServices
import Foundation

enum DraftEditorReadback: Equatable {
    case exact, different, unavailable, awaitingWindow

    static func compare(_ text: String, expected: Data) -> Self {
        Data(text.utf8) == expected ? .exact : .different
    }

    static func inspect(pid: pid_t, url: URL, expected: Data) -> Self {
        guard AXIsProcessTrusted(), !Task.isCancelled,
              pid > 0, !expected.isEmpty, expected.count <= 65_536 else { return .unavailable }
        let application = AXUIElementCreateApplication(pid)
        guard AXUIElementSetMessagingTimeout(application, 0.25) == .success else { return .unavailable }
        let deadline = ContinuousClock.now + .seconds(2)
        let expectedPath = url.resolvingSymlinksInPath().path
        let length = String(decoding: expected, as: UTF8.self).utf16.count

        func check(_ element: AXUIElement) throws {
            var owner: pid_t = 0
            guard !Task.isCancelled, ContinuousClock.now < deadline,
                  AXUIElementGetPid(element, &owner) == .success, owner == pid else {
                throw InspectionError.unavailable
            }
        }

        func read(_ element: AXUIElement, _ key: String) throws -> CFTypeRef? {
            try check(element)
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, key as CFString, &value) {
            case .success: return value
            case .noValue where key == kAXFocusedWindowAttribute: throw InspectionError.noFocusedWindow
            case .noValue, .attributeUnsupported: return nil
            default: throw InspectionError.unavailable
            }
        }

        func link(_ element: AXUIElement, _ key: String) throws -> AXUIElement {
            guard let value = try read(element, key), CFGetTypeID(value) == AXUIElementGetTypeID() else {
                throw InspectionError.unavailable
            }
            return value as! AXUIElement
        }

        func focusedDraft() throws -> (window: AXUIElement, editor: AXUIElement, count: Int) {
            guard try read(application, kAXFrontmostAttribute) as? Bool == true else {
                throw InspectionError.unavailable
            }
            let window = try link(application, kAXFocusedWindowAttribute)
            guard try read(window, kAXRoleAttribute) as? String == kAXWindowRole,
                  try read(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                  try read(window, kAXMinimizedAttribute) as? Bool == false,
                  try read(window, kAXModalAttribute) as? Bool == false,
                  let document = try read(window, kAXDocumentAttribute) as? String,
                  let actual = URL(string: document), actual.isFileURL,
                  [nil, "", "localhost"].contains(actual.host),
                  actual.resolvingSymlinksInPath().path == expectedPath else {
                throw InspectionError.unavailable
            }
            if let sheets = try read(window, "AXSheets"), (sheets as? [AXUIElement])?.isEmpty != true {
                throw InspectionError.unavailable
            }

            let editor = try link(application, kAXFocusedUIElementAttribute)
            guard try read(editor, kAXRoleAttribute) as? String == kAXTextAreaRole,
                  try read(editor, kAXSubroleAttribute) as? String != kAXSecureTextFieldSubrole,
                  try read(editor, "AXProtectedContent") as? Bool != true,
                  CFEqual(try link(editor, kAXWindowAttribute), window) else {
                throw InspectionError.unavailable
            }
            // TextEdit's document editor is inside a scroll area in its draft window.
            var parent = editor
            var inScrollArea = false
            for _ in 0..<12 {
                parent = try link(parent, kAXParentAttribute)
                if CFEqual(parent, window) {
                    guard inScrollArea,
                          let count = try read(editor, kAXNumberOfCharactersAttribute) as? Int,
                          count >= 0 else { throw InspectionError.unavailable }
                    return (window, editor, count)
                }
                switch try read(parent, kAXRoleAttribute) as? String {
                case kAXScrollAreaRole: inScrollArea = true
                case kAXGroupRole, kAXSplitGroupRole: break
                default: throw InspectionError.unavailable
                }
            }
            throw InspectionError.unavailable
        }

        do {
            // Only an absent window on the first lookup is a startup signal.
            // Loss during confirmation remains an ambiguous readback.
            let target: (window: AXUIElement, editor: AXUIElement, count: Int)
            do { target = try focusedDraft() }
            catch InspectionError.noFocusedWindow { return .awaitingWindow }
            var result: Self = .different
            if target.count == length {
                var range = CFRange(location: 0, length: length)
                guard let parameter = AXValueCreate(.cfRange, &range) else { return .unavailable }
                try check(target.editor)
                var value: CFTypeRef?
                guard AXUIElementCopyParameterizedAttributeValue(
                    target.editor, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value
                ) == .success, let text = value as? String, text.utf16.count == length else {
                    return .unavailable
                }
                result = compare(text, expected: expected)
            }
            let confirmed = try focusedDraft()
            try check(confirmed.editor)
            guard CFEqual(confirmed.window, target.window), CFEqual(confirmed.editor, target.editor),
                  confirmed.count == target.count else { return .unavailable }
            return result
        } catch {
            return .unavailable
        }
    }

    private enum InspectionError: Error { case unavailable, noFocusedWindow }
}
