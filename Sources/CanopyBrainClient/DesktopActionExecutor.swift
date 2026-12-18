import AppKit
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
        let document: GoalDocument
    }
    private var goalWindows: [String: GoalWindow] = [:]

    private struct GoalEditor {
        let app: NSRunningApplication
        let window: AXUIElement
        let field: AXUIElement
        let token: String
        let effect: EditorEffect
        let requiresFocus: Bool
        let blank: Bool

        @MainActor func matches() -> Bool {
            guard !Task.isCancelled, !app.isTerminated, field.editable,
                  field.element(kAXWindowAttribute) == window else { return false }
            let root = AXUIElementCreateApplication(app.processIdentifier)
            AXUIElementSetMessagingTimeout(root, 0.25)
            guard (root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)) == window,
                  !requiresFocus || root.element(kAXFocusedUIElementAttribute) == field,
                  !blank || NewDocumentAction.blankDocument(window, field: field, root: root,
                                                            pid: app.processIdentifier),
                  let text = field.read(kAXValueAttribute) as? String else { return false }
            return effect.matches(text, selection: field.selectedRange, document: window.documentIdentity)
        }
    }
    private var goalEditors: [String: GoalEditor] = [:]

    // Read-only observations may update focused, never this implicit target.
    private var implicitEditor = ImplicitEditor<AXUIElement>()
    private var completeObservation = false
    private var trackingGoal = false

    private func bindFocusedEditor() {
        guard let focused, focused.editable else { implicitEditor = ImplicitEditor(); return }
        implicitEditor.bind(focused, selection: focused.selectedRange, value: focused.read(kAXValueAttribute) as? String)
    }

    public func beginGoal() {
        clearGoalWindows()
        trackingGoal = true
        bindFocusedEditor()
        if let app, let window { rememberWindow(app, window, placement: nil) }
    }

    public func clearGoalWindows() {
        trackingGoal = false
        implicitEditor = ImplicitEditor()
        goalWindows.removeAll()
        goalEditors.removeAll()
        createdDocument = nil
    }

    private func recordEditor(_ result: DesktopResult, field: AXUIElement, value: String,
                              selection: NSRange? = nil, requiresFocus: Bool = true,
                              blank: Bool = false) -> DesktopResult {
        guard trackingGoal, result.verified else { return result }
        guard let app, let bundle = app.bundleIdentifier, let window,
              let document = window.documentIdentity, sameGoalWindow(app, window),
              field.element(kAXWindowAttribute) == window, !Task.isCancelled else {
            return .failure("Editor changed during verification")
        }
        let prior = goalEditors[bundle]
        guard prior == nil || (prior?.window == window && prior?.field == field && prior?.app == app)
        else { return .failure("Editor changed during task") }
        if requiresFocus || implicitEditor.field == field {
            implicitEditor.bind(field, selection: selection ?? field.selectedRange, value: value)
        }
        goalEditors[bundle] = GoalEditor(app: app, window: window, field: field,
            token: prior?.token ?? UUID().uuidString,
            effect: EditorEffect(value, selection: selection, document: document),
            requiresFocus: requiresFocus, blank: blank)
        return result
    }

    private func rememberWindow(_ app: NSRunningApplication, _ handle: AXUIElement, placement: String?) {
        guard let bundle = app.bundleIdentifier else { return }
        if let old = goalWindows[bundle], old.app == app, old.handle == handle {
            goalWindows[bundle] = GoalWindow(app: app, handle: handle, id: old.id,
                                             placement: placement ?? old.placement, document: old.document)
        } else {
            goalWindows[bundle] = GoalWindow(app: app, handle: handle, id: UUID().uuidString,
                placement: placement, document: handle.goalDocument(bundle: bundle))
        }
    }

    /// Called after the correlated post-action observation. Recheck earlier
    /// placements too, including when a different application is now active.
    public func withWindowEvidence(_ result: DesktopResult, action: DesktopAction) -> DesktopResult {
        guard result.verified else { return result }
        if action.kind == "open" {
            bindFocusedEditor()
            if let app, let window { rememberWindow(app, window, placement: nil) }
        }
        var enriched = result
        for (bundle, entry) in goalEditors where entry.matches() {
            enriched.editors[bundle] = entry.token
        }
        guard !goalWindows.isEmpty else { return enriched }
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

    public func captureScope() -> WindowCaptureScope? {
        guard let app, let window, let bundle = app.bundleIdentifier, !app.isTerminated,
              documentMatches(window) else { return nil }
        return WindowCaptureScope.focused(pid: app.processIdentifier, bundle: bundle, observedWindow: window)
    }

    public func observe(bundleID: String? = nil) -> DesktopObservation? {
        completeObservation = false
        defer {
            if trackingGoal, implicitEditor.field != nil {
                let sameEditor = focused == implicitEditor.field && focused?.editable == true
                implicitEditor.observe(focused, selection: sameEditor ? focused?.selectedRange : nil,
                                       value: sameEditor ? focused?.read(kAXValueAttribute) as? String : nil)
            }
        }
        let previousHandles = handles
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
        var scan = SearchScan()
        let start = ProcessInfo.processInfo.systemUptime
        var offset = 0
        while offset < queue.count, offset < 160, ProcessInfo.processInfo.systemUptime - start < SearchScan.budget {
            let element = queue[offset]
            offset += 1
            let role = element.string(kAXRoleAttribute)
            if role.isEmpty { scan.complete = false }
            var editorName: String?
            if ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) {
                guard let raw = element.editorLabel(role: role, scan: &scan) else { continue }
                editorName = String(filter.redactSecrets(raw).redactedText.prefix(96))
            } else if element.sensitive { continue }
            if AXTreeCrawler.interactiveRoles.contains(role) || ["AXScrollArea", "AXScrollBar"].contains(role) {
                let frame = AXTreeCrawler.frameAttribute(element) ?? .zero
                let name = editorName ?? label(element)
                let previous = previousHandles.first { id, old in
                    old == element && previousSnapshots[id]?.role == role && previousSnapshots[id]?.label == name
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
            var raw: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &raw)
            if status == .success, let children = raw as? [AXUIElement] {
                if queue.count + children.count > 160 { scan.complete = false }
                queue.append(contentsOf: children.prefix(160 - queue.count))
            } else if status != .noValue && status != .attributeUnsupported {
                scan.complete = false
            }
        }
        completeObservation = scan.finished(visited: offset, queued: queue.count,
                                            elapsed: ProcessInfo.processInfo.systemUptime - start)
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
        let state: EditorEffect
        let expires: ContinuousClock.Instant
        var approved = false
    }
    private var editLease: EditLease?

    public func clearReview() { editLease = nil }

    private func sameGoalWindow(_ target: NSRunningApplication, _ current: AXUIElement?,
                                kind: String = "editor") -> Bool {
        guard trackingGoal else { return true }
        guard let bundle = target.bundleIdentifier, let prior = goalWindows[bundle] else {
            return kind == "new_document" && current == nil
        }
        return GoalTarget.acceptsWindow(kind: kind, sameProcess: prior.app == target, sameWindow: prior.handle == current,
                                        expected: prior.document, current: prior.handle.goalDocument(bundle: bundle))
    }

    public func beginReview(_ request: EditReview, mode: BrainExecutionMode) -> Bool {
        editLease = nil
        guard request.valid, request.mode == mode, let app, let window,
              sameGoalWindow(app, window), goalEditors.values.allSatisfy({ $0.matches() }),
              !EditorTarget.search(request.editorLabel) ||
                EditorTarget.uniqueSearch(ref: request.editorRef, elements: Array(snapshots.values),
                                          complete: completeObservation),
              let field = handles[request.editorRef], field.editable,
              !trackingGoal || (request.command.kind != "type" && request.command.args.expect != "current_editor")
                || implicitEditor.field == field,
              let document = window.documentIdentity,
              goalEditors[request.targetApp].map({ $0.field == field }) ?? true,
              let value = field.read(kAXValueAttribute) as? String else { return false }
        let selection = field.selectedRange
        if trackingGoal, field == implicitEditor.field,
           !implicitEditor.matches(field, selection: selection, value: value) { return false }
        let lease = EditLease(review: request, pid: app.processIdentifier, window: window,
                              field: field, selection: selection,
                              state: EditorEffect(value, document: document),
                              expires: .now + .seconds(30))
        guard leaseMatches(lease) else { return false }
        editLease = lease
        return true
    }

    private func leaseLabelMatches(_ field: AXUIElement, _ label: String) -> Bool {
        guard EditorTarget.search(label) else { return field.rawLabel.utf8.elementsEqual(label.utf8) }
        var scan = SearchScan()
        guard let current = field.editorLabel(role: field.string(kAXRoleAttribute), scan: &scan) else { return false }
        return scan.complete && current.utf8.elementsEqual(label.utf8)
    }

    private func leaseMatches(_ lease: EditLease) -> Bool {
        let request = lease.review
        guard let app, app.processIdentifier == lease.pid, !app.isTerminated,
              app.bundleIdentifier == request.targetApp, request.mode == .background || app.isActive,
              lease.window == window, lease.window.bool(kAXModalAttribute) != true,
              let el = handles[request.editorRef], el == lease.field, el.editable,
              el.element(kAXWindowAttribute) == lease.window, el.string(kAXRoleAttribute) == request.editorRole,
              leaseLabelMatches(el, request.editorLabel),
              let value = el.read(kAXValueAttribute) as? String,
              lease.state.matches(value, selection: nil, document: lease.window.documentIdentity),
              lease.selection == el.selectedRange,
              lease.expires > .now else { return false }
        if request.command.kind == "type" || request.command.args.expect == "current_editor" {
            return (request.command.kind != "type" || lease.selection != nil)
                && (!trackingGoal || implicitEditor.matches(el, selection: lease.selection, value: value)) && focused == el
                && AXUIElementCreateApplication(lease.pid).element(kAXFocusedUIElementAttribute) == el
        }
        return true
    }

    // Both approval and the final pre-write check need a complete, fresh scan.
    // Include the last AX call and lease validation in the search deadline.
    private func refreshLease(_ lease: EditLease) -> DesktopObservation? {
        let request = lease.review
        let start = ProcessInfo.processInfo.systemUptime
        guard let fresh = observe(bundleID: request.targetApp),
              request.command.kind != "type" || fresh.focusedEditor?.ref == request.editorRef,
              leaseMatches(lease) else { return nil }
        if EditorTarget.search(request.editorLabel) {
            guard EditorTarget.uniqueSearch(ref: request.editorRef, elements: fresh.elements,
                                            complete: completeObservation),
                  ProcessInfo.processInfo.systemUptime - start < SearchScan.budget else { return nil }
        }
        return fresh
    }

    public func approveReview(_ request: EditReview, mode: BrainExecutionMode) -> DesktopObservation? {
        guard var lease = editLease, !lease.approved, request.mode == mode,
              request == lease.review, let fresh = refreshLease(lease)
        else { clearReview(); return nil }
        lease.approved = true
        editLease = lease
        return fresh
    }

    public func execute(_ action: DesktopAction, sessionID: String, mode: BrainExecutionMode) async -> DesktopResult {
        let lease = editLease
        clearReview()
        guard !Task.isCancelled, mode == .drive || mode == .background else {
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
        if trackingGoal && ["type", "press"].contains(action.kind) {
            guard let focused, focused.editable, let selection = focused.selectedRange,
                  implicitEditor.matches(focused, selection: selection, value: focused.read(kAXValueAttribute) as? String)
            else {
                return .failure("Originally focused editor changed")
            }
        }
        // Approval covers this edit only. A dependent edit must also retain
        // the exact editor and the effect verified earlier in this task.
        if !["verify", "inspect"].contains(action.kind) {
            let editsField = ["type", "press", "ax_set", "focus"].contains(action.kind)
            guard !trackingGoal || !editsField || goalWindows[bundle] != nil,
                  action.kind == "open" || sameGoalWindow(target, window, kind: action.kind),
                  goalEditors.values.allSatisfy({ $0.matches() }), !Task.isCancelled else {
                return .failure("An earlier editor changed")
            }
            if let prior = goalEditors[bundle] {
                let field = action.element.flatMap { handles[$0] } ?? focused
                guard action.kind != "new_document", prior.app == target, prior.window == window,
                      !editsField || prior.field == field
                else { return .failure("Dependent action targets a different editor") }
            }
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
            let result = await NewDocumentAction.create(target: target, observedWindow: window,
                requireOpenPanel: goalWindows[bundle]?.document == .openPanel) { win, field in
                self.createdDocument = (win, field)
            }
            guard result.verified, let createdDocument else { return result }
            window = createdDocument.window
            rememberWindow(target, createdDocument.window, placement: nil)
            return recordEditor(result, field: createdDocument.field, value: "", blank: true)
        }
        if action.kind == "verify", action.args.expect == "scoped_window" {
            // The signed permit already matched this process's bundle. The
            // correlated observation will recheck the actual placement.
            guard mode == .background, let entry = goalWindows[bundle], entry.placement != nil,
                  entry.app == target, !target.isTerminated, documentMatches(entry.handle),
                  sameGoalWindow(target, entry.placement == "minimize" ? entry.handle : window,
                                 kind: "scoped_window"), !Task.isCancelled else {
                return .failure("Background window changed")
            }
            return .success("Scoped background window matched")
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
            !Task.isCancelled && !target.isTerminated && (mode == .background || target.isActive)
                && app == target && self.window == window && documentMatches(window)
                && window.bool(kAXModalAttribute) != true
                && (root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)) == window
        }
        func readyToWrite(_ field: AXUIElement) -> Bool {
            guard let lease else { return action.kind == "type" && controls.stillCurrent() }
            guard lease.field == field else { return false }
            if !EditorTarget.search(lease.review.editorLabel) {
                return controls.stillCurrent() && leaseMatches(lease)
            }
            let start = ProcessInfo.processInfo.systemUptime
            return refreshLease(lease) != nil && self.window == window && controls.stillCurrent()
                && ProcessInfo.processInfo.systemUptime - start < SearchScan.budget
        }
        switch action.kind {
        case "press":
            guard action.element == nil, let keys = action.args.keys, let field = focused else {
                return .failure("A selection shortcut requires a focused editor")
            }
            return await controls.shortcut(keys, field: field, root: root,
                                           expectedEditor: trackingGoal ? implicitEditor : nil) { result, value, selection in
                recordEditor(result, field: field, value: value, selection: selection)
            }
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
                return await controls.moveSlider(el, snapshot: old, state: state, percent: value)
            }
            return await controls.select(el, snapshot: old, state: state, choice: value, mode: mode)
        case "verify", "inspect":
            guard let fresh = observe(bundleID: bundle), self.window == window,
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
            let effect = EditorEffect.operation(length: value.utf16.count, selection: selection)
            guard EditorEffect.allows(action.args.expect, operation: effect),
                  !trackingGoal || implicitEditor.matches(field, selection: selection, value: value),
                  lease == nil || lease?.selection == selection, readyToWrite(field),
                  field == root.element(kAXFocusedUIElementAttribute), sameGoalWindow(target, window),
                  (field.read(kAXValueAttribute) as? String)?.utf8.elementsEqual(value.utf8) == true,
                  field.selectedRange == selection, !Task.isCancelled,
                  field.set(kAXSelectedTextAttribute, text as CFString) else {
                return .failure("The editor rejected insertion")
            }
            var result = await verify("AX selection replacement matched") {
                (field.read(kAXValueAttribute) as? String) == expected
            }
            if result.verified { result.editEffect = effect }
            return recordEditor(result, field: field, value: expected)
        case "ax_set":
            guard let field = referenced, field.editable, let value = action.args.value,
                  value.utf16.count <= 8192, readyToWrite(field), !Task.isCancelled, field.set(kAXValueAttribute, value as CFString)
            else { return .failure("Cannot set field") }
            let result = await verify("AX field value matched") { (field.read(kAXValueAttribute) as? String) == value }
            return recordEditor(result, field: field, value: value, requiresFocus: false)
        case "focus":
            guard let el = referenced, let ref = action.element, let original = snapshots[ref] else {
                return .failure("Missing focus target")
            }
            if EditorTarget.search(original.label) {
                let start = ProcessInfo.processInfo.systemUptime
                guard let fresh = observe(bundleID: bundle), handles[ref] == el,
                      EditorTarget.uniqueSearch(ref: ref, elements: fresh.elements, complete: completeObservation),
                      controls.stillCurrent(), sameGoalWindow(target, window),
                      ProcessInfo.processInfo.systemUptime - start < SearchScan.budget else {
                    return .failure("Search focus target is ambiguous")
                }
            }
            guard !Task.isCancelled, el.set(kAXFocusedAttribute, kCFBooleanTrue)
            else { return .failure("Cannot focus element") }
            let result = await verify("AX focus matched") { root.element(kAXFocusedUIElementAttribute) == el }
            guard result.verified, el.editable, let text = el.read(kAXValueAttribute) as? String else { return result }
            return recordEditor(result, field: el, value: text)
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
    fileprivate func editorLabel(role: String, scan: inout SearchScan) -> String? {
        let (title, description) = scan.parts(title: stringResult(kAXTitleAttribute),
                                              description: stringResult(kAXDescriptionAttribute))
        guard !AXTreeCrawler.isSecureField(role: role, subrole: string(kAXSubroleAttribute),
                                           title: title, descriptionText: description) else { return nil }
        return title.isEmpty ? description : title
    }

    private func stringResult(_ attribute: String) -> (AXError, String?) {
        var raw: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(self, attribute as CFString, &raw)
        if raw != nil && !(raw is String) { return (.failure, nil) }
        return (status, raw as? String)
    }

    @MainActor func goalDocument(bundle: String) -> GoalDocument {
        let (status, path) = stringResult(kAXDocumentAttribute)
        return GoalDocument(status: status, path: path,
                            openPanel: bundle == "com.apple.TextEdit" && NewDocumentAction.isOpenPanel(self))
    }

    var documentIdentity: String? {
        let (status, path) = stringResult(kAXDocumentAttribute)
        return EditorTarget.document(status: status, path: path)
    }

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
        AXUIElementSetAttributeValue(self, key as CFString, value) == .success
    }
}
