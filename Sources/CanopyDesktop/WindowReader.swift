import AppKit
import ApplicationServices
import CanopyBrainClient

/// A local excerpt is untrusted display data. Never parse it as a plan.
/// No activation, clipboard, screenshots or file reads.
public enum WindowReader {
    public enum Failure: LocalizedError, Equatable {
        case unsupported, permission, inactive, unsafe, changed, unavailable, exhausted

        public var errorDescription: String? {
            switch self {
            case .unsupported: "Reading is unavailable for this app."
            case .permission: "Reading requires Accessibility access for Canopy."
            case .inactive: "Bring the intended app window forward before reading."
            case .unsafe: "Reading is blocked because the window may contain private content or credentials."
            case .changed: "The document or its visible text changed. Inspect it before retrying."
            case .unavailable: "No accessible document text was available. Images and scanned pages may require OCR."
            case .exhausted: "The window could not be inspected within the read limit."
            }
        }
    }

    static let limit = 2_048
    static let nodeLimit = 160
    static let depthLimit = 32
    static let denseValueLimit = 8_192

    public static func supports(_ app: MacApp) -> Bool {
        switch app {
        case .textEdit, .preview, .finder, .mail, .safari, .chrome, .notes, .calendar, .numbers, .excel: true
        default: false
        }
    }

    static func childRange(count: Int, offset: Int, remaining: Int) throws -> Range<Int>? {
        guard offset >= 0, count >= offset else { throw Failure.changed }
        guard offset < count else { return nil }
        guard remaining > 0 else { throw Failure.exhausted }
        return offset..<(offset + min(16, remaining, count - offset))
    }

    static func sensitive(_ labels: String...) -> Bool {
        guard labels.allSatisfy({ $0.utf8.count <= denseValueLimit }) else { return true }
        let text = PromptInjectionFilter().normalize(labels.joined(separator: " "))
        return ["secure", "password", "passcode", "private", "protected", "incognito"].contains(where: text.contains)
    }

    @MainActor
    public static func read(_ app: MacApp) async throws -> String {
        try await read(app, boundTo: nil)
    }

    @MainActor
    package static func read(_ app: MacApp, boundTo target: WindowReadTarget?) async throws -> String {
        try Task.checkCancellation()
        guard supports(app) else { throw Failure.unsupported }
        guard AXIsProcessTrusted() else { throw Failure.permission }
        let workspace = NSWorkspace.shared
        guard let process = workspace.frontmostApplication,
              !process.isTerminated, process.bundleIdentifier == app.bundle,
              process.processIdentifier > 0,
              target.map({ $0.pid == process.processIdentifier }) ?? true else { throw Failure.inactive }
        let text = try await capture(app, pid: process.processIdentifier, target: target)
        try Task.checkCancellation()
        guard !process.isTerminated, workspace.frontmostApplication == process,
              process.bundleIdentifier == app.bundle else { throw Failure.changed }
        return text
    }

    // Only the exact bound window handle crosses actors for read-only comparison.
    private static func capture(_ app: MacApp, pid: pid_t, target: WindowReadTarget?) async throws -> String {
        let session = Session(pid: pid, app: app, target: target)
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

    static func boundedRange(_ visible: CFRange, total: Int, maxLength: Int = limit) -> CFRange? {
        guard total > 0, visible.location >= 0, visible.location < total, visible.length > 0,
              visible.length <= total - visible.location else { return nil }
        return CFRange(location: visible.location, length: min(maxLength, visible.length))
    }

    static func displayText(_ text: String, requested: Int, maxLength: Int = limit) throws -> String {
        guard requested > 0, requested <= maxLength, text.utf16.count <= requested else { throw Failure.changed }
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
        let target: WindowReadTarget?
        private let scanDeadline = ContinuousClock.now.advanced(by: .milliseconds(2400))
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
            guard target?.matches(window) ?? true else { throw Failure.changed }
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

        private func children(_ element: AXUIElement, offset: Int, remaining: Int, name: String = kAXChildrenAttribute) throws -> [AXUIElement] {
            try check(element)
            var count = 0
            switch AXUIElementGetAttributeValueCount(element, name as CFString, &count) {
            case .success: break
            case .attributeUnsupported, .noValue: return []
            default: throw Failure.changed
            }
            guard let range = try childRange(count: count, offset: offset, remaining: remaining) else { return [] }
            var values: CFArray?
            guard AXUIElementCopyAttributeValues(element, name as CFString, offset, range.count, &values) == .success,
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
            return try visibleText(item, maxLength: limit)
        }

        private func visibleText(_ item: AXUIElement, maxLength: Int) throws -> String? {
            guard let total = try attribute(item, kAXNumberOfCharactersAttribute) as? Int,
                  let raw = try attribute(item, kAXVisibleCharacterRangeAttribute),
                  CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
            var visible = CFRange()
            guard AXValueGetValue(raw as! AXValue, .cfRange, &visible),
                  var range = boundedRange(visible, total: total, maxLength: maxLength),
                  let parameter = AXValueCreate(.cfRange, &range) else { return nil }
            try check(item)
            var value: CFTypeRef?
            let status = AXUIElementCopyParameterizedAttributeValue(
                item, kAXStringForRangeParameterizedAttribute as CFString, parameter, &value)
            guard status == .success, let text = value as? String else { return nil }
            do { return try displayText(text, requested: range.length, maxLength: maxLength) }
            catch Failure.unavailable { return nil }
        }

        // Browser chrome is checked independently of the document budget. A private
        // mode indicator may live in a toolbar sibling of the active web area.
        private func validateBrowserChrome(_ window: AXUIElement) throws {
            var budget = 256
            func walk(_ parent: AXUIElement, depth: Int) throws {
                guard depth < depthLimit else { throw Failure.exhausted }
                var offset = 0
                while let page = try next(parent, offset: &offset, remaining: budget) {
                    for item in page {
                        budget -= 1
                        guard let role = try attribute(item, kAXRoleAttribute) as? String else { throw Failure.changed }
                        if role == "AXWebArea" { continue }
                        guard try !protected(item) else { throw Failure.unsafe }
                        if role == "AXStaticText",
                           let text = try attribute(item, kAXValueAttribute) as? String, sensitive(text) {
                            throw Failure.unsafe
                        }
                        if ["AXGroup", "AXGenericContainer", "AXSplitGroup", "AXTabGroup", "AXToolbar", "AXScrollArea",
                            "AXButton", "AXMenuButton", "AXRadioGroup"].contains(role) {
                            try walk(item, depth: depth + 1)
                        }
                    }
                }
            }
            try walk(window, depth: 0)
        }

        private func next(_ parent: AXUIElement, offset: inout Int, remaining: Int,
                          name: String = kAXChildrenAttribute) throws -> [AXUIElement]? {
            let page = try children(parent, offset: offset, remaining: remaining, name: name)
            offset += page.count
            return page.isEmpty ? nil : page
        }

        private func denseLabel(_ item: AXUIElement, role: String) throws -> String? {
            if role == "AXTextArea" { return try visibleText(item, maxLength: denseValueLimit) }
            // Only read scalar values from the display roles in Profile.section.
            // Editable fields and browser controls never reach this code.
            var label: String?
            let names = role == "AXStaticText" || role == "AXCell"
                ? [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute]
                : [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute]
            for name in names {
                let raw = try attribute(item, name)
                if let value = raw as? String, !value.isEmpty {
                    guard value.utf16.count <= denseValueLimit else { return nil }
                    label = try? displayText(value, requested: denseValueLimit, maxLength: denseValueLimit)
                    if label != nil { break }
                } else if role == "AXCell", name == kAXValueAttribute,
                          let number = raw as? NSNumber {
                    label = number.stringValue
                    break
                }
            }
            if role == "AXLink",
               let url = try attribute(item, kAXURLAttribute) as? URL, let origin = publicLink(url) {
                return label.map { $0 + " (" + origin + ")" } ?? origin
            }
            return label
        }

        private func denseExcerpt(_ window: AXUIElement, profile: Profile, validate: () throws -> Void) throws -> String {
            if profile.browser { try validateBrowserChrome(window) }
            guard let bounds = try frame(window) else { throw Failure.unavailable }
            var budget = profile.nodes
            // Keep all inspected fragments until privacy checks run, including
            // fragments that will fall outside the final per-section allowances.
            var fragments: [Fragment] = []
            var seen: Set<AXUIElement> = []
            var selectedItems: Set<AXUIElement> = []
            var retainedBytes: [Section: Int] = [:]
            var webAreas: [(AXUIElement, URL?)] = []

            struct Branch {
                let element: AXUIElement
                let ancestors: [String]
                let clips: [CGRect]
                let selected: Bool
                let row: Int?
                var offset = 0
                var childAttribute = kAXChildrenAttribute
                var labeledCell = false
            }

            func prepare(_ branch: inout Branch) throws {
                let role = branch.ancestors.last ?? ""
                if ["AXTable", "AXOutline", "AXGrid"].contains(role) {
                    var count = 0
                    try check(branch.element)
                    if AXUIElementGetAttributeValueCount(branch.element, "AXVisibleRows" as CFString, &count) == .success,
                       count > 0 { branch.childAttribute = "AXVisibleRows" }
                }
                if ["AXTable", "AXOutline", "AXGrid", "AXList", "AXLayoutArea", "AXBrowser"].contains(role) {
                    for key in ["AXSelectedRows", "AXSelectedChildren", "AXSelectedCells"] {
                        var count = 0
                        try check(branch.element)
                        if AXUIElementGetAttributeValueCount(branch.element, key as CFString, &count) == .success,
                           count > 0 {
                            selectedItems.formUnion(
                                try children(branch.element, offset: 0, remaining: 16, name: key))
                        }
                    }
                }
            }

            // Rotate after every page of siblings. A virtualized listing can have
            // hundreds of rows beside a single, deeply nested document pane.
            var branches = [Branch(element: window, ancestors: [], clips: [bounds], selected: false, row: nil)]
            var cursor = 0
            scan: while cursor < branches.count, budget > 0, ContinuousClock.now < scanDeadline {
                var branch = branches[cursor]
                cursor += 1
                if branch.offset == 0 { try prepare(&branch) }
                let siblings = branch.ancestors.isEmpty ? profile.nodes : (profile.browser ? 320 : 192)
                let pageSize = min(budget, siblings - branch.offset, 16)
                guard let page = try next(branch.element, offset: &branch.offset, remaining: pageSize,
                                          name: branch.childAttribute) else { continue }

                for item in page {
                    guard budget > 0, ContinuousClock.now < scanDeadline else { break scan }
                    budget -= 1
                    guard seen.insert(item).inserted,
                          let role = try attribute(item, kAXRoleAttribute) as? String else { continue }
                    let canDescend = profile.descends(role)
                    let kind = profile.section(role: role, ancestors: branch.ancestors, selected: false)
                    guard canDescend || kind != nil,
                          try attribute(item, "AXHidden") as? Bool != true,
                          try attribute(item, "AXVisible") as? Bool != false,
                          CFEqual(try linked(item, kAXParentAttribute), branch.element) else { continue }
                    guard try !protected(item) else { throw Failure.unsafe }
                    let itemSelected = try attribute(item, kAXSelectedAttribute) as? Bool == true
                    let selected = branch.selected || itemSelected || selectedItems.contains(item)
                    let row = role == "AXRow" ? profile.nodes - budget : branch.row
                    var clips = branch.clips
                    let visible = try frame(item).flatMap { WindowInspection.visiblePortion(of: $0, within: clips) }
                    if role == kAXScrollAreaRole || role == "AXWebArea" {
                        guard let visible else { continue }
                        clips.append(visible)
                    }
                    if role == "AXWebArea", profile.browser {
                        webAreas.append((item, try attribute(item, kAXURLAttribute) as? URL))
                    }
                    var labeledCell = branch.labeledCell
                    if !labeledCell, visible != nil, let section = profile.section(role: role, ancestors: branch.ancestors, selected: selected),
                       retainedBytes[section, default: 0] < profile.bytes,
                       let text = try denseLabel(item, role: role) {
                        retainedBytes[section, default: 0] += text.utf8.count
                        fragments.append(.init(section: section, text: text, row: row, rowLabel: role == "AXRow"))
                        labeledCell = role == "AXCell"
                    }
                    if canDescend, branch.ancestors.count + 1 < depthLimit {
                        let subrole = try attribute(item, kAXSubroleAttribute) as? String ?? ""
                        let semantic = subrole.hasPrefix("AXLandmark") ? subrole : role
                        branches.append(.init(element: item, ancestors: branch.ancestors + [semantic],
                                              clips: clips, selected: selected, row: row, labeledCell: labeledCell))
                    }
                }
                if page.count == pageSize, branch.offset < siblings { branches.append(branch) }
            }

            try validate()
            if profile.browser {
                try validateBrowserChrome(window)
                guard !webAreas.isEmpty else { throw Failure.unavailable }
                for (area, url) in webAreas {
                    guard try attribute(area, kAXURLAttribute) as? URL == url else { throw Failure.changed }
                }
            }
            let text = try render(fragments, budget: profile.bytes)
            try validate()
            return text
        }

        func excerpt() throws -> String {
            let application = AXUIElementCreateApplication(pid)
            guard AXUIElementSetMessagingTimeout(application, 0.25) == .success else { throw Failure.unavailable }
            let window = try focusedWindow(application)
            func documentIdentity() throws -> String? {
                let raw = try attribute(window, kAXDocumentAttribute)
                return (raw as? URL)?.absoluteString ?? raw as? String
            }
            let document = try documentIdentity()
            func validate() throws {
                guard CFEqual(try focusedWindow(application), window),
                      try documentIdentity() == document else { throw Failure.changed }
            }

            if app != .textEdit && app != .preview {
                return try denseExcerpt(window, profile: .init(app: app), validate: validate)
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
                            guard let cleaned = ScreenSecrets.area(first, online: false),
                                  !RequestSecrets.blocks(cleaned) else { throw Failure.unsafe }
                            return cleaned
                        }
                    }
                }
            }
            guard let text = try search(window, scroll: false, depth: 1) else { throw Failure.unavailable }
            return text
        }
    }
}
