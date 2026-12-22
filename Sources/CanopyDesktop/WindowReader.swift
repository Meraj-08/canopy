import AppKit
import ApplicationServices

/// A local excerpt is untrusted display data. Never parse it as a plan.
/// No activation, clipboard, screenshots, raw AXValue strings or file reads.
public enum WindowReader {
    public enum Failure: LocalizedError, Equatable {
        case unsupported, permission, inactive, unsafe, changed, unavailable, exhausted

        public var errorDescription: String? {
            switch self {
            case .unsupported: "Reading is available for TextEdit and Preview only."
            case .permission: "Reading requires Accessibility access. Allow it in Canopy Setup."
            case .inactive: "Add Open TextEdit or Open Preview on the line before Read to bring the document forward."
            case .unsafe: "Close dialogs and leave protected fields before reading."
            case .changed: "The document or its visible text changed. Inspect it before retrying."
            case .unavailable: "No accessible document text was available. Images and scanned pages may require OCR."
            case .exhausted: "The window could not be inspected within the read limit."
            }
        }
    }

    static let limit = 2_048
    static let nodeLimit = 160
    static let depthLimit = 32

    static func childRange(count: Int, offset: Int, remaining: Int) throws -> Range<Int>? {
        guard offset >= 0, count >= offset else { throw Failure.changed }
        guard offset < count else { return nil }
        guard remaining > 0 else { throw Failure.exhausted }
        return offset..<(offset + min(16, remaining, count - offset))
    }

    static func sensitive(_ labels: String...) -> Bool {
        let text = labels.joined(separator: " ").lowercased()
        return ["secure", "password", "passcode", "private", "protected", "incognito"].contains(where: text.contains)
    }

    @MainActor
    public static func read(_ app: MacApp) async throws -> String {
        try Task.checkCancellation()
        guard app == .textEdit || app == .preview else { throw Failure.unsupported }
        guard AXIsProcessTrusted() else { throw Failure.permission }
        let workspace = NSWorkspace.shared
        guard let process = workspace.frontmostApplication,
              !process.isTerminated, process.bundleIdentifier == app.bundle,
              process.processIdentifier > 0 else { throw Failure.inactive }
        let text = try await capture(app, pid: process.processIdentifier)
        try Task.checkCancellation()
        guard !process.isTerminated, workspace.frontmostApplication == process,
              process.bundleIdentifier == app.bundle else { throw Failure.changed }
        return text
    }

    // AX references remain local to this nonisolated worker.
    private static func capture(_ app: MacApp, pid: pid_t) async throws -> String {
        let session = Session(pid: pid, app: app)
        return try session.excerpt()
    }

    enum Visit: Equatable { case skip, descend, read }

    static func policy(app: MacApp, role: String, subrole: String?, inScrollArea: Bool,
                       protected: Bool) -> Visit {
        guard app == .textEdit || app == .preview, !protected,
              !sensitive(role, subrole ?? "") else { return .skip }
        switch role {
        case kAXScrollAreaRole, kAXGroupRole, kAXSplitGroupRole, kAXTabGroupRole: return .descend
        case "AXPDFPage" where app == .preview: return .descend
        case kAXTextAreaRole where inScrollArea: return .read
        case kAXStaticTextRole where app == .preview && inScrollArea: return .read
        default: return .skip
        }
    }

    static func validDocumentPath(app: MacApp, roles: [String]) -> Bool {
        guard roles.contains(kAXScrollAreaRole) else { return false }
        if app == .preview { return roles.contains("AXPDFPage") }
        return app == .textEdit
    }

    static func boundedRange(_ visible: CFRange, total: Int) -> CFRange? {
        guard total > 0, visible.location >= 0, visible.location < total, visible.length > 0,
              visible.length <= total - visible.location else { return nil }
        return CFRange(location: visible.location, length: min(limit, visible.length))
    }

    static func displayText(_ text: String, requested: Int) throws -> String {
        guard requested > 0, requested <= limit, text.utf16.count <= requested else { throw Failure.changed }
        let cleaned = text.unicodeScalars.filter {
            if $0 == "\n" || $0 == "\r" || $0 == "\t" { return true }
            // Preserve joiners used by Indic scripts, remove directional overrides.
            if $0.value == 0x200C || $0.value == 0x200D { return true }
            return !CharacterSet.controlCharacters.contains($0)
        }
        let result = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { throw Failure.unavailable }
        return result
    }

    private struct Session {
        let pid: pid_t
        let app: MacApp
        private let deadline = ContinuousClock.now.advanced(by: .seconds(3))

        private func check(_ element: AXUIElement) throws {
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw Failure.exhausted }
            var owner: pid_t = 0
            guard AXUIElementGetPid(element, &owner) == .success, owner == pid else { throw Failure.changed }
        }

        private func attribute(_ element: AXUIElement, _ name: String) throws -> CFTypeRef? {
            try check(element)
            var value: CFTypeRef?
            switch AXUIElementCopyAttributeValue(element, name as CFString, &value) {
            case .success: return value
            case .attributeUnsupported, .noValue: return nil
            case .apiDisabled: throw Failure.permission
            default: throw Failure.changed
            }
        }

        private func linked(_ element: AXUIElement, _ name: String) throws -> AXUIElement {
            guard let raw = try attribute(element, name),
                  CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw Failure.changed }
            let child = raw as! AXUIElement
            try check(child)
            return child
        }

        private func protected(_ item: AXUIElement, rolesChecked: Bool = false) throws -> Bool {
            for name in ["AXProtectedContent", "AXPrivate"] {
                if let flag = try attribute(item, name), flag as? Bool != false { return true }
            }
            if !rolesChecked {
                guard let role = try attribute(item, kAXRoleAttribute) as? String,
                      !sensitive(role, try attribute(item, kAXSubroleAttribute) as? String ?? "") else { return true }
            }
            for name in [kAXIdentifierAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute] {
                if let text = try attribute(item, name) as? String, sensitive(text) { return true }
            }
            return false
        }

        private func focusedWindow(_ application: AXUIElement) throws -> AXUIElement {
            guard try attribute(application, kAXFrontmostAttribute) as? Bool == true else { throw Failure.inactive }
            let window = try linked(application, kAXFocusedWindowAttribute)
            guard try attribute(window, kAXRoleAttribute) as? String == kAXWindowRole,
                  try attribute(window, kAXSubroleAttribute) as? String == kAXStandardWindowSubrole,
                  try attribute(window, kAXModalAttribute) as? Bool == false,
                  try attribute(window, kAXMinimizedAttribute) as? Bool == false,
                  try !protected(window) else { throw Failure.unsafe }
            if let sheets = try attribute(window, "AXSheets"),
               (sheets as? [AXUIElement])?.isEmpty != true { throw Failure.unsafe }
            if let raw = try attribute(application, kAXFocusedUIElementAttribute) {
                guard CFGetTypeID(raw) == AXUIElementGetTypeID() else { throw Failure.changed }
                let focused = raw as! AXUIElement
                guard try !protected(focused) else { throw Failure.unsafe }
            }
            return window
        }

        private func children(_ element: AXUIElement, offset: Int, remaining: Int) throws -> [AXUIElement] {
            try check(element)
            var count = 0
            switch AXUIElementGetAttributeValueCount(element, kAXChildrenAttribute as CFString, &count) {
            case .success: break
            case .attributeUnsupported, .noValue: return []
            default: throw Failure.changed
            }
            guard let range = try childRange(count: count, offset: offset, remaining: remaining) else { return [] }
            var values: CFArray?
            guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, offset, range.count, &values) == .success,
                  let nodes = values as? [AXUIElement], nodes.count == range.count else { throw Failure.changed }
            return nodes
        }

        private func visit(_ item: AXUIElement, inScrollArea: Bool) throws -> (Visit, Bool) {
            let role = try attribute(item, kAXRoleAttribute) as? String ?? ""
            let subrole = try attribute(item, kAXSubroleAttribute) as? String
            let decision = policy(app: app, role: role, subrole: subrole,
                                  inScrollArea: inScrollArea, protected: false)
            guard decision != .skip, try !protected(item, rolesChecked: true),
                  try attribute(item, "AXHidden") as? Bool != true,
                  try attribute(item, "AXVisible") as? Bool != false else { return (.skip, false) }
            return (decision, inScrollArea || role == kAXScrollAreaRole)
        }

        private func frame(_ item: AXUIElement) throws -> CGRect? {
            guard let position = try attribute(item, kAXPositionAttribute),
                  let size = try attribute(item, kAXSizeAttribute) else { return nil }
            return WindowInspection.frame(position: position, size: size)
        }

        // Rewalk the actual parent chain on each read. Preview sidebars and
        // annotation editors can expose the same text roles as PDF content.
        private func isDocument(_ item: AXUIElement, in window: AXUIElement) throws -> Bool {
            var current = item
            var roles = [String]()
            guard let content = try frame(item), let bounds = try frame(window) else { return false }
            var clips = [bounds]
            for _ in 0..<depthLimit {
                current = try linked(current, kAXParentAttribute)
                if CFEqual(current, window) {
                    return validDocumentPath(app: app, roles: roles) &&
                        WindowInspection.visiblePortion(of: content, within: clips) != nil
                }
                guard let role = try attribute(current, kAXRoleAttribute) as? String,
                      try visit(current, inScrollArea: false).0 == .descend else { return false }
                roles.append(role)
                if role == kAXScrollAreaRole {
                    guard let viewport = try frame(current) else { return false }
                    clips.append(viewport)
                }
            }
            return false
        }

        private func readRange(_ item: AXUIElement, window: AXUIElement) throws -> String? {
            guard CFEqual(try linked(item, kAXWindowAttribute), window),
                  try visit(item, inScrollArea: true).0 == .read else { throw Failure.changed }
            guard try isDocument(item, in: window) else { return nil }
            guard let total = try attribute(item, kAXNumberOfCharactersAttribute) as? Int,
                  let raw = try attribute(item, kAXVisibleCharacterRangeAttribute),
                  CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var visible = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &visible),
                  var range = boundedRange(visible, total: total),
                  let parameter = AXValueCreate(.cfRange, &range) else { return nil }
            try check(item)
            var value: CFTypeRef?
            let status = AXUIElementCopyParameterizedAttributeValue(
                item, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value)
            guard status == .success, let text = value as? String else { return nil }
            do { return try displayText(text, requested: range.length) }
            catch Failure.unavailable { return nil }
        }

        func excerpt() throws -> String {
            let application = AXUIElementCreateApplication(pid)
            guard AXUIElementSetMessagingTimeout(application, 0.25) == .success else { throw Failure.unavailable }
            let window = try focusedWindow(application)
            let document = try attribute(window, kAXDocumentAttribute) as? String
            func validate() throws {
                guard CFEqual(try focusedWindow(application), window),
                      try attribute(window, kAXDocumentAttribute) as? String == document else { throw Failure.changed }
            }

            var budget = nodeLimit
            func search(_ parent: AXUIElement, scroll: Bool, depth: Int) throws -> String? {
                var offset = 0
                while true {
                    let page = try children(parent, offset: offset, remaining: budget)
                    guard !page.isEmpty else { return nil }
                    offset += page.count
                    for item in page {
                        guard budget > 0 else { throw Failure.exhausted }
                        budget -= 1
                        let (decision, nested) = try visit(item, inScrollArea: scroll)
                        switch decision {
                        case .skip: continue
                        case .descend:
                            guard depth < depthLimit else { throw Failure.exhausted }
                            if let text = try search(item, scroll: nested, depth: depth + 1) { return text }
                        case .read:
                            try validate()
                            guard let first = try readRange(item, window: window) else { continue }
                            try validate()
                            guard try readRange(item, window: window) == first else { throw Failure.changed }
                            try validate()
                            try check(item)
                            return first
                        }
                    }
                }
            }
            guard let text = try search(window, scroll: false, depth: 1) else { throw Failure.unavailable }
            return text
        }
    }
}
