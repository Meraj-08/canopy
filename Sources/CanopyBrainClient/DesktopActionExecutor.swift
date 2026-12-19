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

/// AX handles stay on the Mac. Each wire reference binds to one observed process, window
/// and element. An ordinal in a fresh accessibility tree is never a substitute.
@MainActor
public final class DesktopActionExecutor {
    private let authority: LiveExecutionAuthority?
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
    public private(set) var captureGeneration: UInt64 = 0
    public private(set) var captureHeld = false
    public private(set) var scopeRevoked = false
    public private(set) var hasSecureControl = false
    public private(set) var mediaRequirement: MediaRequirement = .axSufficient
    public private(set) var boundScope: WindowCaptureScope?

    public init(ownerToken: String, requiredPID: pid_t? = nil, requiredDocument: URL? = nil,
                authority: LiveExecutionAuthority? = nil) {
        self.authority = authority
        self.ownerToken = ownerToken
        self.requiredPID = requiredPID
        self.requiredDocument = requiredDocument
    }

    public var currentCaptureBinding: CaptureGrantBinding {
        let omission: CaptureInvalidationReason?
        if scopeRevoked {
            omission = .scopeRevoked
        } else if captureHeld {
            omission = .captureHeld
        } else if hasSecureControl {
            omission = .secureControlDetected
        } else {
            omission = nil
        }
        let boundsArray = boundScope.map {
            [Double($0.bounds.minX), Double($0.bounds.minY), Double($0.bounds.width), Double($0.bounds.height)]
        }
        return CaptureGrantBinding(
            captureGeneration: captureGeneration,
            windowID: boundScope?.windowID == 0 ? nil : boundScope?.windowID,
            displayID: boundScope?.display?.id,
            displayScale: boundScope?.display?.scale,
            windowBounds: boundsArray,
            isHeld: captureHeld,
            isRevoked: scopeRevoked,
            hasSecureControl: hasSecureControl,
            mediaRequirement: mediaRequirement,
            omissionReason: omission
        )
    }

    @discardableResult
    public func bindObservationScope(
        _ scope: WindowCaptureScope,
        mediaRequirement: MediaRequirement = .axSufficient,
        hasSecureControl: Bool = false
    ) -> UInt64 {
        captureGeneration &+= 1
        boundScope = scope
        self.mediaRequirement = mediaRequirement
        self.hasSecureControl = hasSecureControl
        captureHeld = false
        scopeRevoked = false
        return captureGeneration
    }

    @discardableResult
    public func holdCapture() -> UInt64 {
        captureGeneration &+= 1
        captureHeld = true
        return captureGeneration
    }

    @discardableResult
    public func releaseCaptureHold(freshScope: WindowCaptureScope? = nil) -> UInt64 {
        captureGeneration &+= 1
        captureHeld = false
        if let freshScope {
            boundScope = freshScope
        }
        return captureGeneration
    }

    @discardableResult
    public func revokeCaptureScope() -> UInt64 {
        captureGeneration &+= 1
        scopeRevoked = true
        boundScope = nil
        return captureGeneration
    }

    public func invalidateIfScopeChanged(currentScope: WindowCaptureScope) -> CaptureInvalidationReason? {
        guard let boundScope else { return .scopeRevoked }
        if let reason = boundScope.invalidationReason(comparedTo: currentScope) {
            captureGeneration &+= 1
            if reason == .scopeRevoked {
                scopeRevoked = true
            }
            self.boundScope = nil
            return reason
        }
        return nil
    }

    public func captureScope() -> WindowCaptureScope? {
        guard !requiresHuman, !captureHeld, !scopeRevoked, !hasSecureControl,
              let app, let window, let bundle = app.bundleIdentifier, !app.isTerminated,
              documentMatches(window) else { return nil }
        return WindowCaptureScope.focused(pid: app.processIdentifier, bundle: bundle, observedWindow: window)
    }

    // A fresh local identity on every binding also retires guidance when an
    // editor reuses a window for another document. Never put this on the wire.
    private var binding = UUID()

    /// Passive checks only validate the observed handle. They must never call
    /// observe(), rebind action references or satisfy interruption recovery.
    public func overlayTarget(background: Bool) -> (identity: UUID, frame: CGRect)? {
        guard let app, let window, !app.isTerminated, !app.isHidden,
              background || app.isActive else { return nil }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 0.04)
        guard let current = root.element(kAXFocusedWindowAttribute), current == window else { return nil }
        AXUIElementSetMessagingTimeout(current, 0.04)
        guard current.bool(kAXMinimizedAttribute) == false,
              let frame = AXTreeCrawler.frameAttribute(current) else { return nil }
        return (binding, frame)
    }

    /// Reject a control that moved or changed while the planner was running.
    public func guidanceFrame(ref: Int) -> CGRect? {
        guard let handle = handles[ref], let snapshot = snapshots[ref] else { return nil }
        guard !handle.sensitive,
              handle.string(kAXRoleAttribute) == snapshot.role, label(handle) == snapshot.label,
              let frame = AXTreeCrawler.frameAttribute(handle),
              snapshot.frame == [frame.minX, frame.minY, frame.width, frame.height] else { return nil }
        return frame
    }

    public func observe(bundleID: String? = nil) -> DesktopObservation? {
        binding = UUID()
        captureGeneration &+= 1
        let previousHandles = handles
        requiresHuman = false
        hasSecureControl = false
        scopeRevoked = false
        boundScope = nil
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
            if element.sensitive {
                hasSecureControl = true
                continue
            }
            if role == kAXStaticTextRole && (AXControlPolicy.humanCheck(in: element.string(kAXValueAttribute))
                    || AXControlPolicy.humanCheck(in: label(element))) {
                requiresHuman = true
                hasSecureControl = true
                let marker = AXElementSnapshot(ref: nextReference, role: role, label: "Human verification",
                                               frame: [0, 0, 0, 0], enabled: false)
                nextReference += 1
                return .init(bundleID: bundle, elements: [marker])
            }
            if AXTreeCrawler.interactiveRoles.contains(role) || ["AXScrollArea", "AXScrollBar"].contains(role) {
                let frame = AXTreeCrawler.frameAttribute(element) ?? .zero
                let name = label(element)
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
            if queue.count < 160 {
                let children = element.read(kAXChildrenAttribute) as? [AXUIElement] ?? []
                queue.append(contentsOf: children.prefix(160 - queue.count))
            }
        }
        if !hasSecureControl, WindowCaptureScope.containsSecureControl(in: elements) {
            hasSecureControl = true
        }
        if !requiresHuman, !hasSecureControl {
            boundScope = WindowCaptureScope.focused(pid: target.processIdentifier, bundle: bundle, observedWindow: win)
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

    public func clearReview() {
        editLease = nil
        if captureHeld {
            _ = releaseCaptureHold()
        }
    }

    public func beginReview(_ request: EditReview, mode: BrainExecutionMode) -> Bool {
        editLease = nil
        guard request.valid, request.mode == mode, let app, let window,
              let field = handles[request.editorRef], field.editable,
              let value = field.read(kAXValueAttribute) as? String else { return false }
        let lease = EditLease(review: request, pid: app.processIdentifier, window: window,
                              field: field, selection: field.selectedRange,
                              value: SHA256.hash(data: Data(value.utf8)), expires: .now + .seconds(30))
        guard leaseMatches(lease) else { return false }
        _ = holdCapture()
        editLease = lease
        return true
    }

    private func leaseMatches(_ lease: EditLease) -> Bool {
        let request = lease.review
        guard let app, app.processIdentifier == lease.pid, !app.isTerminated,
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
        captureHeld = false
        captureGeneration &+= 1
        lease.approved = true
        editLease = lease
        return fresh
    }

    public func execute(_ action: DesktopAction, sessionID: String, mode: BrainExecutionMode,
                        grant: ExecutionBroker.Grant? = nil) async -> DesktopResult {
        guard let authority, authority.mode == mode, authority.isActive else {
            clearReview()
            return .failure("Execution revoked")
        }
        guard let grant, let broker = ExecutionBroker.shared else { return .failure("Execution disabled") }
        do {
            try broker.consume(grant, command: action.id, body: action.signedContent(signature: sessionID))
        } catch { return .failure("Missing or spent native grant") }
        let result = await dispatch(action, sessionID: sessionID, mode: mode, authority: authority)
        if result.verified { authority.verified() }
        broker.returned(grant, verified: result.verified)
        return result
    }

    private func dispatch(_ action: DesktopAction, sessionID: String, mode: BrainExecutionMode,
                          authority: LiveExecutionAuthority) async -> DesktopResult {
        let lease = editLease
        clearReview()
        guard !requiresHuman, !Task.isCancelled, mode == .drive || mode == .background else {
            return .failure("Execution disabled")
        }
        guard !captureHeld else {
            return .failure("Capture is held; waiting for a fresh observation")
        }
        guard !scopeRevoked else {
            return .failure("Capture scope revoked")
        }
        guard !hasSecureControl else {
            return .failure("Secure control detected; action blocked")
        }
        guard let target = app, !target.isTerminated, let bundle = target.bundleIdentifier,
              mode == .background || target.isActive else { return .failure("Application no longer targeted") }
        let enforcedBinding: CaptureGrantBinding? = (boundScope != nil || action.permit?.captureGeneration != nil)
            ? currentCaptureBinding
            : nil
        guard permits.authorize(action, ownerToken: ownerToken, sessionID: sessionID, bundleID: bundle,
                                now: Date().timeIntervalSince1970, binding: enforcedBinding, authority: authority) else {
            return .failure("Permit rejected")
        }
        if lease != nil || action.id.hasPrefix("review-") || action.kind == "ax_set" {
            guard let lease, lease.approved, lease.review.matches(action, mode: mode, bundle: bundle),
                  leaseMatches(lease) else { return .failure("Edit approval expired or target changed") }
        }
        if action.kind == "open", mode == .drive, requiredDocument == nil, requiredPID == nil {
            createdDocument = nil
            return await DesktopAppLauncher.open(action, authority: authority)
        }
        if action.kind == "new_document" {
            guard mode == .drive, requiredDocument == nil, requiredPID == nil,
                  action.element == nil, bundle == "com.apple.TextEdit" else {
                return .failure("New documents require foreground TextEdit in Drive")
            }
            createdDocument = nil
            return await NewDocumentAction.create(target: target, observedWindow: window, authority: authority) { win, field in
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
        if let boundScope, let currentBounds = AXTreeCrawler.frameAttribute(window) {
            let currentDisplay = DisplayGeometry.containing(windowBounds: currentBounds, in: WindowDisplay.currentDisplayGeometries())
            let currentScope = WindowCaptureScope(
                pid: target.processIdentifier,
                bundle: bundle,
                windowID: boundScope.windowID,
                bounds: currentBounds,
                display: currentDisplay
            )
            if let reason = invalidateIfScopeChanged(currentScope: currentScope) {
                return .failure("Capture scope invalidated: \(reason.rawValue)")
            }
        }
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
        let controls = AXPresentationControls(window: window, authority: authority) { [self] in
            !Task.isCancelled && !target.isTerminated && (mode == .background || target.isActive)
                && app == target && self.window == window && documentMatches(window)
                && window.bool(kAXModalAttribute) != true
                && (root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute)) == window
        }
        switch action.kind {
        case "press":
            guard action.element == nil, let keys = action.args.keys, let field = focused else {
                return .failure("A selection shortcut requires a focused editor")
            }
            return await controls.shortcut(keys, field: field, root: root)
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
            guard authority.commitWrite(), AXUIElementPerformAction(el, kAXPressAction as CFString) == .success else {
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
            return await WindowPlacement.apply(action, to: window, bundle: bundle, history: windowHistory, authority: authority)
        case "type":
            guard let text = action.args.text, !text.isEmpty, text.utf16.count <= 8192,
                  let field = focused, field == root.element(kAXFocusedUIElementAttribute),
                  field.element(kAXWindowAttribute) == window, field.editable,
                  let value = field.read(kAXValueAttribute) as? String,
                  let selection = field.selectedRange,
                  let expected = Self.inserting(text, into: value, selection: selection)
            else { return .failure("A focused, readable, non-secure editor is required") }
            guard field.set(kAXSelectedTextAttribute, text as CFString, authority: authority) else {
                return .failure("The editor rejected insertion")
            }
            return await verify("AX selection replacement matched") {
                (field.read(kAXValueAttribute) as? String) == expected
            }
        case "ax_set":
            guard let field = referenced, field.editable, let value = action.args.value,
                  value.utf16.count <= 8192, field.set(kAXValueAttribute, value as CFString, authority: authority)
            else { return .failure("Cannot set field") }
            return await verify("AX field value matched") { (field.read(kAXValueAttribute) as? String) == value }
        case "focus":
            guard let el = referenced, el.set(kAXFocusedAttribute, kCFBooleanTrue, authority: authority)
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
            guard old != value, bar.set(kAXValueAttribute, NSNumber(value: value), authority: authority) else {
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

    func set(_ key: String, _ value: CFTypeRef, authority: LiveExecutionAuthority) -> Bool {
        authority.commitWrite() && AXUIElementSetAttributeValue(self, key as CFString, value) == .success
    }
}
