import AppKit
import ApplicationServices

/// AX handles stay on the Mac. A previously blank editor cannot establish that
/// this request created a document. Only the initial Open panel may disappear.
struct NewDocumentBaseline<Window: Hashable> {
    let windows: Set<Window>
    let observed: Window?

    init?(windows: [Window], observed: Window?, focused: Window?) {
        guard windows.count <= 64, Set(windows).count == windows.count,
              focused == observed, observed.map(windows.contains) ?? windows.isEmpty else { return nil }
        self.windows = Set(windows)
        self.observed = observed
    }

    func unchanged(_ current: [Window], focused: Window?) -> Bool {
        focused == observed && current.count == windows.count && Set(current) == windows
    }

    func created(_ candidate: Window, in current: [Window], replacingOpenPanel: Bool) -> Bool {
        guard !windows.contains(candidate) else { return false }
        var expected = windows
        if replacingOpenPanel {
            guard let observed else { return false }
            expected.remove(observed)
        }
        expected.insert(candidate)
        return current.count == expected.count && Set(current) == expected
    }
}

enum NewDocumentPolicy {
    static func newMenuItem(title: String, key: String, modifiers: Int?) -> Bool {
        // AX uses zero for Command alone. Never synthesize the shortcut.
        title == "New" && (key == "n" || key == "N") && modifiers == 0
    }

    static func unsaved(result: AXError, path: String?) -> Bool {
        // AX read failures must never be interpreted as missing file paths.
        result == .noValue || (result == .success && path == "")
    }

    static func blankEditor(role: String, enabled: Bool?, sensitive: Bool, writable: Bool,
                            text: String?, selection: NSRange?) -> Bool {
        role == kAXTextAreaRole && enabled == true && !sensitive && writable &&
            text == "" && selection == NSRange(location: 0, length: 0)
    }
}

/// Stable, content-free diagnostics for the first failed native precondition.
enum NewDocumentPredicate: String, CaseIterable {
    case foreground = "new_document.foreground_accessibility"
    case baseline = "new_document.window_baseline"
    case windowKind = "new_document.window_kind"
    case control = "new_document.new_control"
    case authority = "new_document.commit_authority"
    case delivery = "new_document.delivery"
    case candidate = "new_document.unique_new_window"
    case identity = "new_document.focused_editor_identity"
    case unsaved = "new_document.unsaved_window"
    case editor = "new_document.writable_text_area"
    case value = "new_document.readable_empty_value"
    case selection = "new_document.empty_selection"
    case writable = "new_document.insertion_attribute"
    case stable = "new_document.two_matching_observations"

    var message: String { "TextEdit check failed (" + rawValue + "). Check the original window." }
}

extension DesktopResult {
    package var newDocumentFailureCode: String? {
        NewDocumentPredicate.allCases.first { $0.message == message }?.rawValue
    }
}

/// Called after Drive consent, target checks and single-use permit verification.
/// This operation creates an untitled document only. A subsequent text action
/// must still pass the existing review and perform its own readback.
@MainActor
enum NewDocumentAction {
    static func create(target: NSRunningApplication, observedWindow: AXUIElement?,
                       authority: LiveExecutionAuthority,
                       settle: @MainActor (AXUIElement, AXUIElement) async -> NewDocumentPredicate?) async -> DesktopResult {
        let revision = authority.activeRevision
        let pid = target.processIdentifier
        func active() -> Bool {
            revision != nil && authority.activeRevision == revision && !Task.isCancelled && pid > 0 && !target.isTerminated && target.isActive &&
                target.bundleIdentifier == "com.apple.TextEdit" &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }
        guard active(), AXIsProcessTrusted() else { return .refused(NewDocumentPredicate.foreground.message) }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.25)
        func focus() -> AXUIElement? {
            root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)
        }
        guard let windows = root.read(kAXWindowsAttribute) as? [AXUIElement],
              let baseline = NewDocumentBaseline(windows: windows, observed: observedWindow, focused: focus())
        else { return .refused(NewDocumentPredicate.baseline.message) }

        let command: AXUIElement?
        let replacingPanel: Bool
        if let win = observedWindow {
            guard belongs(win, to: pid), win.string(kAXRoleAttribute) == kAXWindowRole else {
                return .refused(NewDocumentPredicate.identity.message)
            }
            switch win.string(kAXSubroleAttribute) {
            case kAXDialogSubrole:
                command = newDocumentButton(win)
                replacingPanel = true
            case kAXStandardWindowSubrole where win.bool(kAXModalAttribute) == false:
                command = newMenuItem(root)
                replacingPanel = false
            default:
                return .refused(NewDocumentPredicate.windowKind.message)
            }
        } else {
            command = newMenuItem(root)
            replacingPanel = false
        }
        guard let command, belongs(command, to: pid), !command.sensitive,
              command.bool(kAXEnabledAttribute) == true,
              let before = root.read(kAXWindowsAttribute) as? [AXUIElement],
              baseline.unchanged(before, focused: focus()), active() else {
            return .refused(NewDocumentPredicate.control.message)
        }
        // A timeout can mean AX actually delivered the press. Never retry it.
        guard authority.commitWrite() else { return .refused(NewDocumentPredicate.authority.message) }
        guard AXUIElementPerformAction(command, kAXPressAction as CFString) == .success else {
            return .failure(NewDocumentPredicate.delivery.message)
        }

        let deadline = ContinuousClock.now + .seconds(2)
        var candidate: AXUIElement?
        var failure = NewDocumentPredicate.candidate
        while active(), ContinuousClock.now < deadline {
            guard let current = root.read(kAXWindowsAttribute) as? [AXUIElement] else { break }
            let additions = current.filter { !baseline.windows.contains($0) }
            guard additions.count <= 1 else { return .failure(NewDocumentPredicate.candidate.message) }
            if let win = additions.first {
                if let candidate, candidate != win { return .failure(NewDocumentPredicate.candidate.message) }
                candidate = win
                if baseline.created(win, in: current, replacingOpenPanel: replacingPanel) {
                    failure = .identity
                    if root.element(kAXFocusedWindowAttribute) == win,
                       let field = root.element(kAXFocusedUIElementAttribute) {
                        if let failed = blankDocumentFailure(win, field: field, root: root, pid: pid) {
                            failure = failed
                        } else {
                            if let failed = await settle(win, field) { return .failure(failed.message) }
                            guard active(), let finalWindows = root.read(kAXWindowsAttribute) as? [AXUIElement],
                                  baseline.created(win, in: finalWindows, replacingOpenPanel: replacingPanel),
                                  root.element(kAXFocusedWindowAttribute) == win,
                                  root.element(kAXFocusedUIElementAttribute) == field else {
                                return .failure(NewDocumentPredicate.identity.message)
                            }
                            return .success("AX verified a new focused blank unsaved TextEdit document")
                        }
                    }
                }
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
        }
        return .failure(failure.message)
    }

    private static func belongs(_ element: AXUIElement, to pid: pid_t) -> Bool {
        var owner: pid_t = 0
        return AXUIElementGetPid(element, &owner) == .success && owner == pid
    }

    private static func child(_ parent: AXUIElement, role: String, title: String? = nil) -> AXUIElement? {
        guard let items = parent.read(kAXChildrenAttribute) as? [AXUIElement], items.count <= 128 else { return nil }
        let found = items.filter {
            $0.string(kAXRoleAttribute) == role && (title == nil || $0.string(kAXTitleAttribute) == title)
        }
        return found.count == 1 ? found.first : nil
    }

    private static func newMenuItem(_ root: AXUIElement) -> AXUIElement? {
        guard let bar = root.element(kAXMenuBarAttribute),
              let file = child(bar, role: kAXMenuBarItemRole, title: "File"),
              let menu = child(file, role: kAXMenuRole),
              let item = child(menu, role: kAXMenuItemRole, title: "New"),
              NewDocumentPolicy.newMenuItem(
                title: item.string(kAXTitleAttribute), key: item.string(kAXMenuItemCmdCharAttribute),
                modifiers: (item.read(kAXMenuItemCmdModifiersAttribute) as? NSNumber)?.intValue
              ) else { return nil }
        return item
    }

    private static func newDocumentButton(_ panel: AXUIElement) -> AXUIElement? {
        guard panel.element(kAXDefaultButtonAttribute)?.string(kAXTitleAttribute) == "Open",
              panel.element(kAXCancelButtonAttribute)?.string(kAXTitleAttribute) == "Cancel",
              let button = child(panel, role: kAXButtonRole, title: "New Document"),
              button.element(kAXWindowAttribute) == panel else { return nil }
        return button
    }

    static func blankDocumentFailure(_ win: AXUIElement, field: AXUIElement,
                                     root: AXUIElement, pid: pid_t) -> NewDocumentPredicate? {
        guard belongs(win, to: pid), win.string(kAXRoleAttribute) == kAXWindowRole,
              win.string(kAXSubroleAttribute) == kAXStandardWindowSubrole,
              win.bool(kAXModalAttribute) == false else { return .windowKind }
        guard root.element(kAXFocusedWindowAttribute) == win,
              root.element(kAXFocusedUIElementAttribute) == field, belongs(field, to: pid),
              field.element(kAXWindowAttribute) == win else { return .identity }
        var path: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(win, kAXDocumentAttribute as CFString, &path)
        guard win.bool(kAXEditedAttribute) == false,
              NewDocumentPolicy.unsaved(result: status, path: path as? String) else { return .unsaved }
        guard field.string(kAXRoleAttribute) == kAXTextAreaRole, field.editable,
              field.bool(kAXEnabledAttribute) == true, !field.sensitive else { return .editor }
        let selection = field.selectedRange
        guard selection == NSRange(location: 0, length: 0) else { return .selection }
        guard let text = field.editorText, text.isEmpty else { return .value }
        guard field.insertionAttribute(bundle: "com.apple.TextEdit", text: text,
                                       selection: selection, allowBlankValue: true) != nil else { return .writable }
        guard root.element(kAXFocusedUIElementAttribute) == field,
              root.element(kAXFocusedWindowAttribute) == win else { return .identity }
        return nil
    }

    static func blankDocument(_ win: AXUIElement, field: AXUIElement, root: AXUIElement, pid: pid_t) -> Bool {
        blankDocumentFailure(win, field: field, root: root, pid: pid) == nil
    }
}
