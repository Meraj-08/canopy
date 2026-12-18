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
        EditorTarget.document(status: result, path: path) == ""
    }

    static func blankEditor(role: String, enabled: Bool?, sensitive: Bool, writable: Bool,
                            text: String?, selection: NSRange?) -> Bool {
        role == kAXTextAreaRole && enabled == true && !sensitive && writable &&
            text == "" && selection == NSRange(location: 0, length: 0)
    }
}

/// Called after Drive consent, target checks and single-use permit verification.
/// This operation creates an untitled document only. A subsequent text action
/// must still pass the existing review and perform its own readback.
@MainActor
enum NewDocumentAction {
    static func create(target: NSRunningApplication, observedWindow: AXUIElement?,
                       requireOpenPanel: Bool, verified: (AXUIElement, AXUIElement) -> Void) async -> DesktopResult {
        let pid = target.processIdentifier
        func active() -> Bool {
            !Task.isCancelled && pid > 0 && !target.isTerminated && target.isActive &&
                target.bundleIdentifier == "com.apple.TextEdit" &&
                NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
        }
        guard active(), AXIsProcessTrusted() else { return .failure("TextEdit must be active and accessible") }
        let root = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(root, 0.25)
        func focus() -> AXUIElement? {
            root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)
        }
        guard let windows = root.read(kAXWindowsAttribute) as? [AXUIElement],
              let baseline = NewDocumentBaseline(windows: windows, observed: observedWindow, focused: focus())
        else { return .failure("TextEdit windows changed before creation") }

        let command: AXUIElement?
        let replacingPanel: Bool
        if let win = observedWindow {
            guard belongs(win, to: pid), win.string(kAXRoleAttribute) == kAXWindowRole else {
                return .failure("Unexpected TextEdit target")
            }
            switch win.string(kAXSubroleAttribute) {
            case kAXDialogSubrole:
                command = newDocumentButton(win)
                replacingPanel = true
            case kAXStandardWindowSubrole where win.bool(kAXModalAttribute) == false:
                command = newMenuItem(root)
                replacingPanel = false
            default:
                return .failure("Unsupported TextEdit dialog or window")
            }
        } else {
            command = newMenuItem(root)
            replacingPanel = false
        }
        if requireOpenPanel {
            guard replacingPanel, let panel = observedWindow,
                  panel.goalDocument(bundle: "com.apple.TextEdit") == .openPanel,
                  let command, newDocumentButton(panel) == command else {
                return .failure("TextEdit Open panel changed before creation")
            }
        }
        guard let command, belongs(command, to: pid), !command.sensitive,
              command.bool(kAXEnabledAttribute) == true,
              let before = root.read(kAXWindowsAttribute) as? [AXUIElement],
              baseline.unchanged(before, focused: focus()), active() else {
            return .failure("No unique, enabled New Document action in the observed TextEdit window")
        }
        // A timeout can mean AX actually delivered the press. Never retry it.
        guard AXUIElementPerformAction(command, kAXPressAction as CFString) == .success else {
            return .failure("Could not confirm New Document delivery. Check TextEdit.")
        }

        let deadline = ContinuousClock.now + .seconds(2)
        var candidate: AXUIElement?
        while active(), ContinuousClock.now < deadline {
            guard let current = root.read(kAXWindowsAttribute) as? [AXUIElement] else { break }
            let additions = current.filter { !baseline.windows.contains($0) }
            guard additions.count <= 1 else { break }
            if let win = additions.first {
                if let candidate, candidate != win { break }
                candidate = win
                if baseline.created(win, in: current, replacingOpenPanel: replacingPanel),
                   root.element(kAXFocusedWindowAttribute) == win,
                   let field = root.element(kAXFocusedUIElementAttribute),
                   blankDocument(win, field: field, root: root, pid: pid),
                   root.element(kAXFocusedWindowAttribute) == win, active() {
                    verified(win, field)
                    return .success("AX verified a new focused blank unsaved TextEdit document")
                }
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
        }
        return .failure("No verified new blank TextEdit document. Check TextEdit before trying again.")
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

    static func isOpenPanel(_ window: AXUIElement) -> Bool {
        window.string(kAXRoleAttribute) == kAXWindowRole &&
            window.string(kAXSubroleAttribute) == kAXDialogSubrole && newDocumentButton(window) != nil
    }

    private static func newDocumentButton(_ panel: AXUIElement) -> AXUIElement? {
        guard panel.element(kAXDefaultButtonAttribute)?.string(kAXTitleAttribute) == "Open",
              panel.element(kAXCancelButtonAttribute)?.string(kAXTitleAttribute) == "Cancel",
              let button = child(panel, role: kAXButtonRole, title: "New Document"),
              button.element(kAXWindowAttribute) == panel else { return nil }
        return button
    }

    static func blankDocument(_ win: AXUIElement, field: AXUIElement, root: AXUIElement, pid: pid_t) -> Bool {
        guard belongs(win, to: pid), win.string(kAXRoleAttribute) == kAXWindowRole,
              win.string(kAXSubroleAttribute) == kAXStandardWindowSubrole,
              win.bool(kAXModalAttribute) == false, win.bool(kAXEditedAttribute) == false,
              root.element(kAXFocusedUIElementAttribute) == field, belongs(field, to: pid),
              field.element(kAXWindowAttribute) == win, field.editable else { return false }
        var path: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(win, kAXDocumentAttribute as CFString, &path)
        guard path == nil || path is String,
              NewDocumentPolicy.unsaved(result: status, path: path as? String) else { return false }
        var writable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &writable) == .success
        else { return false }
        return NewDocumentPolicy.blankEditor(
            role: field.string(kAXRoleAttribute), enabled: field.bool(kAXEnabledAttribute),
            sensitive: field.sensitive, writable: writable.boolValue,
            text: field.read(kAXValueAttribute) as? String, selection: field.selectedRange
        ) && root.element(kAXFocusedUIElementAttribute) == field
    }
}
