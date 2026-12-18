import AppKit
import CryptoKit
import ApplicationServices

public struct DesktopObservation: Sendable {
    public let bundleID: String
    public let elements: [AXElementSnapshot]

    var focusedEditor: AXElementSnapshot? {
        let focused = elements.filter(\.focused)
        guard focused.count == 1, let editor = focused.first, editor.enabled, !editor.secure,
              ["AXTextField", "AXTextArea", "AXComboBox"].contains(editor.role) else { return nil }
        return editor
    }
}

/// Local identity retained across executor replacement. Never sent over the socket.
@MainActor public struct RecoveryTarget {
    public let bundleID: String
    let pid: pid_t?
    let window: AXUIElement?

    func accepts(_ observation: DesktopObservation, pid: pid_t, window: AXUIElement?) -> Bool {
        guard observation.bundleID == bundleID, pid > 0, self.pid == nil || self.pid == pid,
              let window, self.window == nil || self.window == window else { return false }
        return observation.elements.contains { control in
            control.enabled && !control.secure && !control.role.isEmpty &&
                control.frame.count == 4 && control.frame.allSatisfy(\.isFinite) &&
                control.frame[2] > 0 && control.frame[3] > 0
        }
    }
}

/// AX handles stay on the Mac. Each wire reference binds to one observed process, window
/// and element. An ordinal in a fresh accessibility tree is never a substitute.
@MainActor
public final class DesktopActionExecutor {
    private let ownerToken: String
    private let requiredPID: pid_t?
    private let requiredDocument: URL?
    private let filter = PromptInjectionFilter()
    private let windowHistory = WindowHistory()
    private var permits = LocalPermitGuard()
    private var nextReference = 1
    private var requiresHuman = false
    private var app: NSRunningApplication?
    private var window: AXUIElement?
    private var focused: AXUIElement?
    private var createdDocument: (window: AXUIElement, field: AXUIElement)?
    private var handles: [Int: AXUIElement] = [:]
    private var states: [Int: Int] = [:]
    private var presentationStates: [Int: AXPresentationControls.State] = [:]
    private var snapshots: [Int: AXElementSnapshot] = [:]

    public init(ownerToken: String, requiredPID: pid_t? = nil, requiredDocument: URL? = nil) {
        self.ownerToken = ownerToken
        self.requiredPID = requiredPID
        self.requiredDocument = requiredDocument
    }

    // Task-local references. Never infer window identity from a bundle or title.
    private struct GoalWindow {
        let app: NSRunningApplication
        let handle: AXUIElement
        let id: String
        let placement: String?
    }
    private var goalWindows: [String: GoalWindow] = [:]

    public func clearGoalWindows() { goalWindows.removeAll() }

    private func rememberWindow(_ app: NSRunningApplication, _ handle: AXUIElement, placement: String?) {
        guard let bundle = app.bundleIdentifier else { return }
        if let old = goalWindows[bundle], old.app == app, old.handle == handle {
            goalWindows[bundle] = GoalWindow(app: app, handle: handle, id: old.id,
                                             placement: placement ?? old.placement)
        } else {
            goalWindows[bundle] = GoalWindow(app: app, handle: handle, id: UUID().uuidString, placement: placement)
        }
    }

    /// Called after the correlated post-action observation. Recheck earlier
    /// placements too, including when a different application is now active.
    public func withWindowEvidence(_ result: DesktopResult, action: DesktopAction) -> DesktopResult {
        guard result.verified, !requiresHuman, !Task.isCancelled else { return result }
        if action.kind == "open", let app, let window { rememberWindow(app, window, placement: nil) }
        guard !goalWindows.isEmpty else { return result }
        var enriched = result
        let displays = WindowDisplay.current()
        for (bundle, entry) in goalWindows {
            guard entry.placement != nil || (action.kind == "open" && entry.app == app) else { continue }
            let win = entry.handle
            guard !entry.app.isTerminated, !entry.app.isHidden else { continue }
            if win.bool(kAXMinimizedAttribute) == true {
                enriched.windows[bundle] = [entry.id, "minimized"]
                continue
            }
            let root = AXUIElementCreateApplication(entry.app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.25)
            guard (root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)) == win,
                  win.bool(kAXMinimizedAttribute) == false, win.bool("AXFullScreen") == false,
                  let frame = AXTreeCrawler.frameAttribute(win), !frame.isEmpty,
                  let index = displays.firstIndex(where: { $0.bounds.contains(CGPoint(x: frame.midX, y: frame.midY)) })
            else { continue }
            let area = displays[index].workArea
            var facts = [entry.id, "visible", "display \(index + 1)"]
            for name in ["left", "right", "top left", "top right", "bottom left", "bottom right", "center", "maximize"] {
                if let wanted = WindowPlacement.destination(position: name, window: frame, workArea: area),
                   WindowPlacement.matches(frame, wanted) { facts.append(name) }
            }
            if let request = entry.placement, request.hasPrefix("frame "),
               let wanted = WindowDisplay.destination(request, window: frame, displays: displays),
               WindowPlacement.matches(frame, wanted) { facts.append(request) }
            enriched.windows[bundle] = facts
        }
        return enriched
    }

    public func recoveryTarget(for action: DesktopAction? = nil) -> RecoveryTarget? {
        // Launch can create a process. New Document and Minimize can change focus
        // within a process. Other writes must be checked on the same AX window.
        if let action, action.kind == "open", let name = action.args.target,
           let destination = DesktopAppLauncher.applications[name.lowercased()] {
            return RecoveryTarget(bundleID: destination, pid: nil, window: nil)
        }
        guard let app, let bundle = app.bundleIdentifier else { return nil }
        let changesWindow = action?.kind == "new_document" || action?.kind == "minimize"
        return RecoveryTarget(bundleID: bundle, pid: app.processIdentifier, window: changesWindow ? nil : window)
    }

    public func observeForRecovery(_ target: RecoveryTarget, mode: BrainExecutionMode) -> DesktopObservation? {
        guard let observation = observe(bundleID: target.bundleID), let app, !app.isTerminated,
              mode == .background || (mode == .drive && app.isActive),
              let window, target.accepts(observation, pid: app.processIdentifier, window: window),
              window.string(kAXRoleAttribute) == kAXWindowRole,
              let frame = AXTreeCrawler.frameAttribute(window), !frame.isEmpty else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        guard window == (root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)) else {
            return nil
        }
        return observation
    }

    public func captureScope() -> WindowCaptureScope? {
        guard !requiresHuman, let app, let window, let bundle = app.bundleIdentifier, !app.isTerminated,
              documentMatches(window) else { return nil }
        return WindowCaptureScope.focused(pid: app.processIdentifier, bundle: bundle, observedWindow: window)
    }

    public func observe(bundleID: String? = nil) -> DesktopObservation? {
        let previousHandles = handles
        requiresHuman = false
        let previousSnapshots = snapshots
        handles.removeAll()
        states.removeAll()
        presentationStates.removeAll()
        snapshots.removeAll()
        app = nil
        window = nil
        focused = nil
        let target: NSRunningApplication?
        if let bundleID {
            let matches = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
                .filter { requiredPID == nil || requiredPID == $0.processIdentifier }
            target = matches.count == 1 ? matches.first : nil
        } else {
            target = NSWorkspace.shared.frontmostApplication
        }
        guard let target, let bundle = target.bundleIdentifier,
              CapturePrivacyFilter().allowsWindow(bundleID: bundle),
              requiredPID == nil || target.processIdentifier == requiredPID else { return nil }
        let identity = DesktopObservation(bundleID: bundle, elements: [])
        app = target
        guard target.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              AXIsProcessTrusted() else { return requiredDocument == nil ? identity : nil }
        let root = AXUIElementCreateApplication(target.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.25)
        guard let win = root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute) else {
            return requiredDocument == nil ? identity : nil
        }
        guard documentMatches(win) else { return nil }
        window = win
        focused = root.element(kAXFocusedUIElementAttribute)
        var elements: [AXElementSnapshot] = []
        var queue = [win]
        let start = Date()
        var offset = 0
        while offset < queue.count, offset < 160, Date().timeIntervalSince(start) < 0.45 {
            let element = queue[offset]
            offset += 1
            let role = element.string(kAXRoleAttribute)
            if element.sensitive { continue }
            if role == kAXStaticTextRole && (AXControlPolicy.humanCheck(in: element.string(kAXValueAttribute))
                    || AXControlPolicy.humanCheck(in: label(element))) {
                // Earlier nodes in this traversal must not remain usable by
                // an editor review or a native operation resuming after a yield.
                requiresHuman = true
                clearReview()
                handles.removeAll()
                snapshots.removeAll()
                states.removeAll()
                presentationStates.removeAll()
                focused = nil
                let marker = AXElementSnapshot(ref: nextReference, role: role, label: "Human verification",
                                               frame: [0, 0, 0, 0], enabled: false)
                nextReference += 1
                return .init(bundleID: bundle, elements: [marker])
            }
            if AXTreeCrawler.interactiveRoles.contains(role) || ["AXScrollArea", "AXScrollBar"].contains(role) {
                let frame = AXTreeCrawler.frameAttribute(element) ?? .zero
                let name = label(element)
                let previous = previousHandles.first { id, old in
                    // The signed slider ref is single-observation, even for an unchanged AX handle.
                    role != kAXSliderRole && old == element && previousSnapshots[id]?.role == role && previousSnapshots[id]?.label == name
                }
                let ref = previous?.key ?? nextReference
                if previous == nil { nextReference += 1 }
                let snapshot = AXElementSnapshot(
                    ref: ref, role: role, label: name,
                    frame: [frame.minX, frame.minY, frame.width, frame.height],
                    enabled: element.bool(kAXEnabledAttribute) != false, focused: element == focused
                )
                handles[ref] = element
                snapshots[ref] = snapshot
                if !name.isEmpty {
                    presentationStates[ref] = AXPresentationControls.state(element, role: role)
                }
                if role == kAXCheckBoxRole || (role == kAXRadioButtonRole && element.string(kAXSubroleAttribute) != "AXTabButton") {
                    states[ref] = element.binaryState
                }
                elements.append(snapshot)
            }
            if queue.count < 160 {
                let children = element.read(kAXChildrenAttribute) as? [AXUIElement] ?? []
                queue.append(contentsOf: children.prefix(160 - queue.count))
            }
        }
        return .init(bundleID: bundle, elements: elements)
    }

    private func label(_ element: AXUIElement) -> String {
        let title = element.string(kAXTitleAttribute)
        let raw = title.isEmpty ? element.string(kAXDescriptionAttribute) : title
        return String(filter.redactSecrets(raw).redactedText.prefix(96))
    }

    private func documentMatches(_ win: AXUIElement) -> Bool {
        guard let requiredDocument else { return true }
        let path = win.string(kAXDocumentAttribute)
        guard let url = URL(string: path), url.isFileURL else { return false }
        return url.resolvingSymlinksInPath().path == requiredDocument.resolvingSymlinksInPath().path
    }

    // AX handles, prior value digest, selection and window identity never leave the Mac.
    private struct EditLease {
        let review: EditReview
        let pid: pid_t
        let window: AXUIElement
        let field: AXUIElement
        let selection: NSRange?
        let value: SHA256.Digest
        let expires: ContinuousClock.Instant
        var approved = false
    }
    private var editLease: EditLease?

    public func clearReview() { editLease = nil }

    public func beginReview(_ request: EditReview, mode: BrainExecutionMode) -> Bool {
        editLease = nil
        guard !requiresHuman, request.valid, request.mode == mode, let app, let window,
              let field = handles[request.editorRef], field.editable,
              let value = field.read(kAXValueAttribute) as? String else { return false }
        let lease = EditLease(review: request, pid: app.processIdentifier, window: window,
                              field: field, selection: field.selectedRange,
                              value: SHA256.hash(data: Data(value.utf8)), expires: .now + .seconds(30))
        guard leaseMatches(lease) else { return false }
        editLease = lease
        return true
    }

    private func leaseMatches(_ lease: EditLease) -> Bool {
        let request = lease.review
        guard !requiresHuman, let app, app.processIdentifier == lease.pid, !app.isTerminated,
              app.bundleIdentifier == request.targetApp, request.mode == .background || app.isActive,
              lease.window == window, lease.window.bool(kAXModalAttribute) != true,
              let el = handles[request.editorRef], el == lease.field, el.editable,
              el.element(kAXWindowAttribute) == lease.window, el.string(kAXRoleAttribute) == request.editorRole,
              el.rawLabel.utf8.elementsEqual(request.editorLabel.utf8),
              let value = el.read(kAXValueAttribute) as? String,
              SHA256.hash(data: Data(value.utf8)) == lease.value, lease.selection == el.selectedRange,
              lease.expires > .now else { return false }
        if request.command.kind == "type" {
            return lease.selection != nil && focused == el &&
                AXUIElementCreateApplication(lease.pid).element(kAXFocusedUIElementAttribute) == el
        }
        return true
    }

    public func approveReview(_ request: EditReview, mode: BrainExecutionMode) -> DesktopObservation? {
        guard var lease = editLease, !lease.approved, request.mode == mode,
              request == lease.review, let fresh = observe(bundleID: request.targetApp),
              request.command.kind != "type" || fresh.focusedEditor?.ref == request.editorRef,
              leaseMatches(lease) else { clearReview(); return nil }
        lease.approved = true
        editLease = lease
        return fresh
    }

    public func execute(_ action: DesktopAction, sessionID: String, mode: BrainExecutionMode) async -> DesktopResult {
        let lease = editLease
        clearReview()
        guard !requiresHuman, !Task.isCancelled, mode == .drive || mode == .background else {
            return .failure("Execution disabled")
        }
        guard let target = app, !target.isTerminated, let bundle = target.bundleIdentifier,
              mode == .background || target.isActive else { return .failure("Application no longer targeted") }
        guard permits.authorize(action, ownerToken: ownerToken, sessionID: sessionID, bundleID: bundle,
                                now: Date().timeIntervalSince1970) else { return .failure("Permit rejected") }
        if lease != nil || action.id.hasPrefix("review-") || action.kind == "ax_set" {
            guard let lease, lease.approved, lease.review.matches(action, mode: mode, bundle: bundle),
                  leaseMatches(lease) else { return .failure("Edit approval expired or target changed") }
        }
        if action.kind == "open", mode == .drive, requiredDocument == nil, requiredPID == nil {
            createdDocument = nil
            return await DesktopAppLauncher.open(action)
        }
        if action.kind == "new_document" {
            guard mode == .drive, requiredDocument == nil, requiredPID == nil,
                  action.element == nil, bundle == "com.apple.TextEdit" else {
                return .failure("New documents require foreground TextEdit in Drive")
            }
            createdDocument = nil
            return await NewDocumentAction.create(target: target, observedWindow: window) { win, field in
                self.createdDocument = (win, field)
            }
        }
        if action.kind == "verify", action.args.expect == bundle {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else {
                return .failure("Expected application is not frontmost")
            }
            return .success("Foreground application identity matched")
        }
        guard let window else { return .failure("Window or Accessibility unavailable") }
        let root = AXUIElementCreateApplication(target.processIdentifier)
        guard window == (root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)),
              documentMatches(window) else { return .failure("Window changed") }
        var referenced: AXUIElement?
        if let id = action.element {
            guard let el = handles[id], let old = snapshots[id],
                  el.element(kAXWindowAttribute) == window, old.role == el.string(kAXRoleAttribute),
                  old.label == label(el), old.enabled, el.bool(kAXEnabledAttribute) != false, !el.sensitive
            else { return .failure("Stale AX reference", retryable: true) }
            referenced = el
        }
        if action.kind == "type" || action.kind == "ax_set" {
            let created = createdDocument
            createdDocument = nil
            if action.args.expect == "new_document" {
                guard mode == .drive, bundle == "com.apple.TextEdit", let created,
                      created.window == window, created.field == focused,
                      action.kind == "type" || referenced == created.field,
                      NewDocumentAction.blankDocument(window, field: created.field, root: root,
                                                      pid: target.processIdentifier),
                      !Task.isCancelled, target.isActive else {
                    return .failure("New blank document changed before editing")
                }
            }
        }
        let controls = AXPresentationControls(window: window) { [self] in
            !requiresHuman && !Task.isCancelled && !target.isTerminated && (mode == .background || target.isActive)
                && app == target && self.window == window && documentMatches(window)
                && window.bool(kAXModalAttribute) != true
                && (root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)) == window
        }
        switch action.kind {
        case "press":
            guard action.element == nil, let keys = action.args.keys, let field = focused else {
                return .failure("A selection shortcut requires a focused editor")
            }
            return await executeSelection(keys, read: {
                guard controls.stillCurrent(), field.editable, field.element(kAXWindowAttribute) == window,
                      let value = field.read(kAXValueAttribute) as? String, let range = field.selectedRange,
                      root.element(kAXFocusedUIElementAttribute) == field
                else { return nil }
                return (value, range)
            }, write: { selection in
                var range = CFRange(location: selection.location, length: selection.length)
                guard let encoded = AXValueCreate(.cfRange, &range), !Task.isCancelled else { return false }
                return field.set(kAXSelectedTextRangeAttribute, encoded)
            })
        case "menu":
            guard action.element == nil, let section = action.args.target, let item = action.args.value else {
                return .failure("A named View menu item is required")
            }
            return await controls.menu(root: root, section: section, item: item)
        case "drag", "select":
            guard let ref = action.element, let el = referenced, let old = snapshots[ref],
                  let state = presentationStates[ref], let value = action.args.value,
                  old.label == el.rawLabel, el.bool(kAXEnabledAttribute) == true,
                  AXControlPolicy.uniqueRef(matching: old.label, in: Array(snapshots.values)) == ref,
                  AXPresentationControls.state(el, role: old.role) == state else {
                return .failure("Expected a unique, unchanged presentation control")
            }
            if action.kind == "drag" {
                guard let permit = action.permit else { return .failure("Missing slider permit") }
                let sliderControls = AXPresentationControls(window: window) { [self] in
                    handles[ref] == el && controls.stillCurrent() && Date().timeIntervalSince1970 < permit.expiresAt
                }
                return await sliderControls.moveSlider(el, snapshot: old, state: state, percent: value)
            }
            return await controls.select(el, snapshot: old, state: state, choice: value, mode: mode)
        case "verify", "inspect":
            guard let fresh = observe(bundleID: bundle), !requiresHuman, self.window == window,
                  app?.processIdentifier == target.processIdentifier, !fresh.elements.isEmpty else {
                return .failure("No fresh accessibility targets in the observed window")
            }
            if action.kind == "inspect" {
                guard let name = action.args.app, !name.isEmpty,
                      name == bundle || name == target.localizedName ||
                      DesktopAppLauncher.applications[name.lowercased()] == bundle else {
                    return .failure("Inspection requires the exact targeted application")
                }
                return .success("Refreshed \(fresh.elements.count) AX elements")
            }
            guard let expected = action.args.expect,
                  let id = AXControlPolicy.uniqueRef(matching: expected, in: fresh.elements),
                  let el = handles[id], el.rawLabel == expected, el.element(kAXWindowAttribute) == window else {
                return .failure("Expected accessible label was missing or ambiguous")
            }
            return .success("Unique AX label matched")
        case "ax_press", "click":
            if let id = action.element, let el = referenced, let old = snapshots[id],
               old.role == kAXDisclosureTriangleRole || old.role == "AXTab" ||
               (old.role == kAXRadioButtonRole && el.string(kAXSubroleAttribute) == "AXTabButton") {
                return await controls.section(action, control: el, observed: presentationStates[id],
                                              snapshot: old, elements: Array(snapshots.values))
            }
            if let id = action.element, let el = referenced, let old = snapshots[id],
               old.role == kAXButtonRole || old.role == kAXMenuButtonRole {
                return await controls.button(action, control: el, snapshot: old, elements: Array(snapshots.values))
            }
            guard let id = action.element, let el = referenced, let old = snapshots[id],
                  let observed = states[id], let current = el.binaryState,
                  let expected = AXControlPolicy.expectedState(for: action, snapshot: old,
                      elements: Array(snapshots.values), observed: observed, current: current),
                  el.rawLabel == old.label, el.bool(kAXEnabledAttribute) == true,
                  window.bool(kAXModalAttribute) != true, !Task.isCancelled else {
                return .failure("Only unambiguous binary presentation controls can be pressed")
            }
            guard AXUIElementPerformAction(el, kAXPressAction as CFString) == .success else {
                return .failure("AX press rejected")
            }
            return await verify("AX control changed from \(current) to \(expected)") {
                el.element(kAXWindowAttribute) == window && el.rawLabel == old.label &&
                el.string(kAXRoleAttribute) == old.role && el.binaryState == expected
            }
        case "move_window", "minimize", "maximize":
            guard window.string(kAXRoleAttribute) == kAXWindowRole,
                  window.bool(kAXModalAttribute) != true else {
                return .failure("Cannot change this window")
            }
            let result = await WindowPlacement.apply(action, to: window, bundle: bundle, history: windowHistory)
            if result.verified {
                rememberWindow(target, window, placement: action.kind == "move_window"
                               ? action.args.position : action.kind)
            }
            return result
        case "type":
            guard let text = action.args.text, !text.isEmpty, text.utf16.count <= 8192,
                  let field = focused, field == root.element(kAXFocusedUIElementAttribute),
                  field.element(kAXWindowAttribute) == window, field.editable,
                  let value = field.read(kAXValueAttribute) as? String,
                  let selection = field.selectedRange,
                  let expected = Self.inserting(text, into: value, selection: selection)
            else { return .failure("A focused, readable, non-secure editor is required") }
            guard field.set(kAXSelectedTextAttribute, text as CFString) else {
                return .failure("The editor rejected insertion")
            }
            var result = await verify("AX selection replacement matched") {
                (field.read(kAXValueAttribute) as? String) == expected
            }
            if result.verified {
                result.editEffect = selection.length > 0 ? "replace_selection"
                    : (selection.location == value.utf16.count ? "append" : "insert")
            }
            return result
        case "ax_set":
            guard let field = referenced, field.editable, let value = action.args.value,
                  value.utf16.count <= 8192, field.set(kAXValueAttribute, value as CFString)
            else { return .failure("Cannot set field") }
            return await verify("AX field value matched") { (field.read(kAXValueAttribute) as? String) == value }
        case "focus":
            guard let el = referenced, el.set(kAXFocusedAttribute, kCFBooleanTrue)
            else { return .failure("Cannot focus element") }
            return await verify("AX focus matched") { root.element(kAXFocusedUIElementAttribute) == el }
        case "scroll":
            guard let dy = action.args.dy, dy != 0, (-4000...4000).contains(dy), action.args.dx == 0 else {
                return .failure("Unsupported scroll direction or distance")
            }
            let bars = handles.values.filter {
                $0.string(kAXRoleAttribute) == kAXScrollBarRole && $0.string(kAXOrientationAttribute) == kAXVerticalOrientationValue
            }
            guard bars.count == 1, let bar = bars.first,
                  let old = (bar.read(kAXValueAttribute) as? NSNumber)?.doubleValue else {
                return .failure("No unambiguous vertical AX scrollbar")
            }
            let value = min(1, max(0, old - Double(dy) / 2000))
            guard old != value, bar.set(kAXValueAttribute, NSNumber(value: value)) else {
                return .failure("Scrollbar did not accept movement")
            }
            return await verify("AX scrollbar moved in requested direction") {
                guard let current = (bar.read(kAXValueAttribute) as? NSNumber)?.doubleValue else { return false }
                return dy > 0 ? current < old : current > old
            }
        default:
            return .failure("Unsupported desktop action: \(action.kind)")
        }
    }

    /// One observation, one guarded write and read-only verification. No editor
    /// value, anchor or preferred column is carried to the next action.
    func executeSelection(_ keys: String, read: () -> (value: String, range: NSRange)?,
                          write: (NSRange) -> Bool) async -> DesktopResult {
        guard !Task.isCancelled, let initial = read() else { return .failure("Editor unavailable or cancelled") }
        let target: NSRange
        switch AXPresentationPolicy.selectionDecision(keys: keys, value: initial.value, current: initial.range) {
        case .unknownDirection:
            return .failure("Selection direction is unknown. Start from a caret and use one Shift command.")
        case .unsupported:
            return .failure("No supported editor selection change")
        case .change(let range):
            target = range
        }

        guard !Task.isCancelled, let fresh = read(), fresh.range == initial.range,
              fresh.value.utf16.elementsEqual(initial.value.utf16), !Task.isCancelled, write(target)
        else { return .failure("Selection changed, cancelled or rejected") }

        for _ in 0..<12 {
            guard !Task.isCancelled, let after = read(),
                  after.value.utf16.elementsEqual(initial.value.utf16), !Task.isCancelled else { break }
            if after.range == target {
                return .success("AX selection range matched without changing text")
            }
            guard after.range == initial.range else { break }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return .failure("Selection write unverified. Check the editor before continuing.")
    }

    static func inserting(_ text: String, into value: String, selection: NSRange) -> String? {
        guard let range = AXPresentationPolicy.editorRange(selection, in: value) else { return nil }
        return value.replacingCharacters(in: range, with: text)
    }

    private func verify(_ evidence: String, check: () -> Bool) async -> DesktopResult {
        for _ in 0..<12 {
            if Task.isCancelled { break }
            if check() { return .success(evidence) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return .failure("Effect could not be verified")
    }
}

extension AXUIElement {
    func read(_ key: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, key as CFString, &value) == .success else { return nil }
        return value
    }

    func element(_ key: String) -> AXUIElement? {
        guard let value = read(key), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    func string(_ key: String) -> String { read(key) as? String ?? "" }
    func bool(_ key: String) -> Bool? { (read(key) as? NSNumber)?.boolValue }

    var binaryState: Int? {
        guard let n = read(kAXValueAttribute) as? NSNumber, n.doubleValue == 0 || n.doubleValue == 1 else { return nil }
        return n.intValue
    }

    var rawLabel: String {
        let title = string(kAXTitleAttribute)
        return title.isEmpty ? string(kAXDescriptionAttribute) : title
    }

    var editable: Bool {
        [kAXTextAreaRole, kAXTextFieldRole, kAXComboBoxRole].contains(string(kAXRoleAttribute))
            && !sensitive && bool(kAXEnabledAttribute) != false
    }

    var sensitive: Bool {
        AXTreeCrawler.isSecureField(role: string(kAXRoleAttribute), subrole: string(kAXSubroleAttribute),
                                    title: string(kAXTitleAttribute), descriptionText: string(kAXDescriptionAttribute))
    }

    var selectedRange: NSRange? {
        guard let value = read(kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range) else { return nil }
        return NSRange(location: range.location, length: range.length)
    }

    func set(_ key: String, _ value: CFTypeRef) -> Bool {
        !Task.isCancelled && AXUIElementSetAttributeValue(self, key as CFString, value) == .success
    }
}
