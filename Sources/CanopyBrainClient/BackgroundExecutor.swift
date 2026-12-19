import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Tracks double-Esc within 1.0s to trigger an immediate hardware-priority kill-switch.
public struct KillSwitchMonitor: Sendable {
    public let windowSeconds: Double
    private var lastEscapeTime: Double?

    public init(windowSeconds: Double = 1.0) {
        self.windowSeconds = windowSeconds
    }

    /// Returns true when the second Escape press arrives inside `windowSeconds`.
    public mutating func registerEscape(at timestamp: Double) -> Bool {
        defer { lastEscapeTime = timestamp }
        guard let prev = lastEscapeTime else { return false }
        if (timestamp - prev) <= windowSeconds {
            lastEscapeTime = nil
            return true
        }
        return false
    }

    public mutating func reset() {
        lastEscapeTime = nil
    }
}

/// Client-side single-use permit verifier ensuring no command can execute twice or after expiry.
public struct LocalPermitGuard: Sendable {
    private var consumed: Set<String> = []
    private var revokedSessions: Set<String> = []

    public init() {}

    public mutating func revokeSession(_ sessionID: String) {
        revokedSessions.insert(sessionID)
    }

    public mutating func verifyAndConsume(_ permit: DispatchPermitToken, expectedTarget: String, now: Double) -> Result<Void, LocalPermitError> {
        if revokedSessions.contains(permit.sessionID) {
            return .failure(.sessionRevoked)
        }
        if consumed.contains(permit.permitID) {
            return .failure(.replayed)
        }
        if now > permit.expiresAt {
            return .failure(.expired)
        }
        if permit.targetApp != "*" && permit.targetApp.lowercased() != expectedTarget.lowercased() {
            return .failure(.targetMismatch(expected: expectedTarget, got: permit.targetApp))
        }
        consumed.insert(permit.permitID)
        return .success(())
    }
}

public enum LocalPermitError: Error, Sendable, Equatable {
    case sessionRevoked
    case replayed
    case expired
    case targetMismatch(expected: String, got: String)
}

/// Snapshot of a window's previous frame for instant reversible `undo`.
public struct WindowUndoSnapshot: Sendable, Equatable {
    public let appName: String
    public let previousFrame: CGRect
    public let timestamp: Double

    public init(appName: String, previousFrame: CGRect, timestamp: Double) {
        self.appName = appName
        self.previousFrame = previousFrame
        self.timestamp = timestamp
    }
}

public struct WindowUndoStack: Sendable {
    public let maxDepth: Int
    private var items: [WindowUndoSnapshot] = []

    public init(maxDepth: Int = 32) {
        self.maxDepth = maxDepth
    }

    public var count: Int { items.count }

    public mutating func push(_ snapshot: WindowUndoSnapshot) {
        items.append(snapshot)
        if items.count > maxDepth {
            items.removeFirst(items.count - maxDepth)
        }
    }

    public mutating func pop() -> WindowUndoSnapshot? {
        items.popLast()
    }

    public mutating func clear() {
        items.removeAll()
    }
}

// MARK: - Background-Mode Bounded, Target-Bound Execution (Zero Process-Only Fallback)

public struct BackgroundScrollState: Sendable, Equatable {
    public let id: String
    public let orientation: String
    public let minimum: Double
    public let maximum: Double
    public let value: Double
    public let enabled: Bool
    public let isSecure: Bool

    public init(
        id: String,
        orientation: String = "vertical",
        minimum: Double = 0.0,
        maximum: Double = 1.0,
        value: Double,
        enabled: Bool = true,
        isSecure: Bool = false
    ) {
        self.id = id
        self.orientation = orientation
        self.minimum = minimum
        self.maximum = maximum
        self.value = value
        self.enabled = enabled
        self.isSecure = isSecure
    }
}

public struct BackgroundEditorState: Sendable, Equatable {
    public let id: String
    public let role: String
    public let value: String
    public let selectedRange: NSRange
    public let enabled: Bool
    public let isSecure: Bool
    public let isFocusedInTargetWindow: Bool

    public init(
        id: String,
        role: String = "AXTextArea",
        value: String,
        selectedRange: NSRange,
        enabled: Bool = true,
        isSecure: Bool = false,
        isFocusedInTargetWindow: Bool = true
    ) {
        self.id = id
        self.role = role
        self.value = value
        self.selectedRange = selectedRange
        self.enabled = enabled
        self.isSecure = isSecure
        self.isFocusedInTargetWindow = isFocusedInTargetWindow
    }
}

public struct BackgroundMenuNode: Sendable, Equatable {
    public let id: String
    public let title: String
    public let role: String
    public let enabled: Bool
    public let isSecure: Bool
    public let inverseTitle: String?
    public let children: [BackgroundMenuNode]

    public init(
        id: String,
        title: String,
        role: String = "AXMenuItem",
        enabled: Bool = true,
        isSecure: Bool = false,
        inverseTitle: String? = nil,
        children: [BackgroundMenuNode] = []
    ) {
        self.id = id
        self.title = title
        self.role = role
        self.enabled = enabled
        self.isSecure = isSecure
        self.inverseTitle = inverseTitle
        self.children = children
    }
}

public enum BackgroundMenuNavigator {
    public static let maxSiblingsPerLevel = 128

    /// Traverses a menu tree along `path` with strict depth bounds, cycle detection,
    /// sibling ambiguity rejection, and enabled/security checks.
    public static func resolve(
        path: [String],
        in root: BackgroundMenuNode,
        requireEnabled: Bool = true
    ) -> Result<BackgroundMenuNode, NativeInputError> {
        guard (MenuPathRequest.minDepth...MenuPathRequest.maxDepth).contains(path.count) else {
            return .failure(.invalidBounds("Menu path depth out of bounds."))
        }
        var current = root
        var visited: Set<String> = [root.id]

        for (levelIndex, segment) in path.enumerated() {
            // Unwrap transparent AXMenu container when present between AXMenuBarItem / AXMenuItem levels.
            let containerChildren: [BackgroundMenuNode]
            if current.children.count == 1 && current.children[0].role == "AXMenu" {
                let menuNode = current.children[0]
                guard visited.insert(menuNode.id).inserted else {
                    return .failure(.invalidBounds("Cycle detected in menu hierarchy."))
                }
                containerChildren = menuNode.children
            } else {
                containerChildren = current.children
            }

            guard containerChildren.count <= maxSiblingsPerLevel else {
                return .failure(.invalidBounds("Menu level '\(current.title)' exceeds \(maxSiblingsPerLevel) entries."))
            }

            let matches = containerChildren.filter { $0.title == segment }
            guard let next = matches.first else {
                return .failure(.unsupportedControl("Menu item '\(segment)' not found under '\(current.title)'."))
            }
            guard matches.count == 1 else {
                return .failure(.ambiguousControl("Multiple menu entries match '\(segment)' at depth \(levelIndex)."))
            }
            guard visited.insert(next.id).inserted else {
                return .failure(.invalidBounds("Cycle detected at menu item '\(segment)'."))
            }
            guard !next.isSecure else {
                return .failure(.modalOrSecureBlocked("Refusing secure menu item '\(segment)'."))
            }
            if requireEnabled && !next.enabled {
                return .failure(.unsupportedControl("Menu item '\(segment)' is disabled."))
            }
            current = next
        }
        return .success(current)
    }
}

@MainActor
public protocol BackgroundSurfaceAdapter: AnyObject {
    func currentTargetIdentity() -> InputTargetIdentity?
    func isTargetModalOrObscured() -> Bool
    func readScrollbars() -> [BackgroundScrollState]
    func setScrollbarValue(id: String, value: Double) -> Bool
    func readFocusedEditor() -> BackgroundEditorState?
    func setEditorSelection(id: String, range: NSRange) -> Bool
    func readMenuBar() -> BackgroundMenuNode?
    func pressMenuItem(id: String) -> Bool
}

/// Non-activating, target-bound Background executor.
/// Never falls back to process-only (`pid`/`bundleID` without `windowID`/document),
/// never steals keyboard focus, and never injects global pointer/drag CGEvents.
@MainActor
public final class BackgroundExecutor {
    public let mode: BrainExecutionMode
    private let authority: LiveExecutionAuthority?
    private let stepSleepMs: UInt64
    private var busy = false

    public init(
        mode: BrainExecutionMode = .background,
        authority: LiveExecutionAuthority? = nil,
        stepSleepMs: UInt64 = 16
    ) {
        self.mode = mode
        self.authority = authority
        self.stepSleepMs = stepSleepMs
    }

    private func validateContext(
        expected: InputTargetIdentity,
        adapter: any BackgroundSurfaceAdapter
    ) -> NativeInputError? {
        guard !Task.isCancelled else { return .authorityRevoked }
        guard mode == .background else {
            return .requiresDriveMode("BackgroundExecutor requires Background mode.")
        }
        if let authority {
            guard authority.mode == .background, authority.isActive else {
                return .authorityRevoked
            }
        }
        guard expected.hasStrictIdentity else {
            return .processOnlyFallbackForbidden("Background action rejected: missing strict window or document identity.")
        }
        guard !adapter.isTargetModalOrObscured() else {
            return .modalOrSecureBlocked("Target window has an active modal, sheet, or secure surface.")
        }
        guard let current = adapter.currentTargetIdentity() else {
            return .processOnlyFallbackForbidden("Background target window/document unavailable; process-only fallback is forbidden.")
        }
        return expected.validateMatch(against: current)
    }

    /// Smoothly scrolls an unambiguous scrollbar inside the bound target window without activating the app.
    public func performSmoothScroll(
        _ request: SmoothScrollRequest,
        adapter: any BackgroundSurfaceAdapter
    ) async -> NativeInputOutcome {
        guard !busy else { return .refused(.busy) }
        busy = true
        defer { busy = false }

        if case .failure(let error) = request.validate() {
            return .refused(error)
        }
        if let err = validateContext(expected: request.target, adapter: adapter) {
            return .refused(err)
        }

        let wantVertical = abs(request.dy) >= abs(request.dx)
        let targetOrientation = wantVertical ? "vertical" : "horizontal"
        let delta = wantVertical ? request.dy : request.dx
        guard delta != 0 else { return .refused(.invalidBounds("Zero scroll delta along primary axis.")) }

        let matchingBars = adapter.readScrollbars().filter {
            $0.orientation == targetOrientation && !$0.isSecure && $0.enabled
        }
        guard let bar = matchingBars.first else {
            return .refused(.unsupportedControl("No enabled \(targetOrientation) scrollbar in bound window."))
        }
        guard matchingBars.count == 1 else {
            return .refused(.ambiguousControl("Multiple \(targetOrientation) scrollbars found; refusing ambiguous scroll."))
        }
        guard bar.maximum > bar.minimum, bar.value.isFinite,
              bar.value >= bar.minimum, bar.value <= bar.maximum else {
            return .refused(.invalidBounds("Scrollbar range is invalid."))
        }

        let span = bar.maximum - bar.minimum
        let normalizedShift = (delta / 2000.0) * span
        let finalValue = min(bar.maximum, max(bar.minimum, bar.value - normalizedShift))
        guard abs(finalValue - bar.value) > 1e-6 else {
            return .refused(.invalidBounds("Scrollbar is already at boundary for requested direction."))
        }

        let deltas = SmoothScrollRequest.stepDeltas(
            dx: wantVertical ? 0 : (finalValue - bar.value),
            dy: wantVertical ? (finalValue - bar.value) : 0,
            steps: request.steps,
            roundToIntegers: false
        )
        let perStepDelayMs = max(0, min(UInt64(request.durationMs / max(1, deltas.count)), stepSleepMs == 0 ? 0 : 100))
        var running = bar.value
        var executed = 0

        for (index, stepDelta) in deltas.enumerated() {
            if let err = validateContext(expected: request.target, adapter: adapter) {
                return .interrupted(err, stepsExecuted: executed, releasedInputs: 0)
            }
            let nextVal = min(bar.maximum, max(bar.minimum, running + (wantVertical ? stepDelta.dy : stepDelta.dx)))
            if let authority, !authority.commitWrite() {
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: 0)
            }
            guard adapter.setScrollbarValue(id: bar.id, value: nextVal) else {
                return .interrupted(.readbackMismatch("Scrollbar rejected step \(index + 1)."),
                                    stepsExecuted: executed, releasedInputs: 0)
            }
            running = nextVal
            executed += 1
            if perStepDelayMs > 0 && index + 1 < deltas.count {
                try? await Task.sleep(for: .milliseconds(perStepDelayMs))
            }
        }

        // Independent post-scroll readback on the exact bound window & scrollbar ID.
        if let err = validateContext(expected: request.target, adapter: adapter) {
            return .interrupted(err, stepsExecuted: executed, releasedInputs: 0)
        }
        guard let after = adapter.readScrollbars().first(where: { $0.id == bar.id }) else {
            return .interrupted(.readbackMismatch("Scrollbar disappeared before readback."),
                                stepsExecuted: executed, releasedInputs: 0)
        }
        let movedCorrectly = delta > 0 ? (after.value < bar.value) : (after.value > bar.value)
        guard movedCorrectly else {
            return .interrupted(.readbackMismatch("Independent readback did not observe scrollbar movement."),
                                stepsExecuted: executed, releasedInputs: 0)
        }
        authority?.verified()
        return .verifiedSuccess(
            "Background smooth scroll moved \(bar.id) from \(String(format: "%.3f", bar.value)) to \(String(format: "%.3f", after.value))",
            steps: executed
        )
    }

    /// Background mode NEVER injects pointer drag-and-drop events.
    public func performDragAndDrop(
        _ request: DragAndDropRequest,
        adapter: any BackgroundSurfaceAdapter
    ) async -> NativeInputOutcome {
        _ = request
        _ = adapter
        return .refused(.requiresDriveMode("Pointer drag-and-drop requires Drive mode; forbidden in Background."))
    }

    /// Performs only non-activating, semantic AX editor selection shortcuts on a bound target window.
    /// Arbitrary key chords or process-wide keystrokes are refused without Drive mode.
    public func performKeyChord(
        _ request: KeyChordRequest,
        adapter: any BackgroundSurfaceAdapter
    ) async -> NativeInputOutcome {
        guard !busy else { return .refused(.busy) }
        busy = true
        defer { busy = false }

        if case .failure(let err) = request.validate() {
            return .refused(err)
        }
        if let err = validateContext(expected: request.target, adapter: adapter) {
            return .refused(err)
        }
        guard let editor = adapter.readFocusedEditor(),
              editor.isFocusedInTargetWindow, editor.enabled, !editor.isSecure,
              ["AXTextArea", "AXTextField", "AXComboBox"].contains(editor.role) else {
            return .refused(.unsupportedControl("Background shortcut requires a non-secure focused editor inside the bound window."))
        }
        guard let destinationRange = AXPresentationPolicy.selection(
            keys: request.selectionShortcutString,
            value: editor.value,
            current: editor.selectedRange
        ) else {
            return .refused(.requiresDriveMode("Shortcut '\(request.chord)' is not a non-activating semantic selection; Drive mode required."))
        }
        if let err = validateContext(expected: request.target, adapter: adapter) {
            return .refused(err)
        }
        if let authority, !authority.commitWrite() {
            return .refused(.authorityRevoked)
        }
        guard adapter.setEditorSelection(id: editor.id, range: destinationRange) else {
            return .interrupted(.readbackMismatch("Editor rejected AX selection update."), stepsExecuted: 1, releasedInputs: 0)
        }
        if let err = validateContext(expected: request.target, adapter: adapter) {
            return .interrupted(err, stepsExecuted: 1, releasedInputs: 0)
        }
        guard let after = adapter.readFocusedEditor(),
              after.id == editor.id,
              after.isFocusedInTargetWindow,
              after.value == editor.value,
              after.selectedRange == destinationRange else {
            return .interrupted(.readbackMismatch("Independent readback failed to confirm selection range."),
                                stepsExecuted: 1, releasedInputs: 0)
        }
        authority?.verified()
        return .verifiedSuccess("Background AX selection shortcut '\(request.selectionShortcutString)' verified")
    }

    /// Traverses a bounded menu hierarchy inside the bound target window and verifies readback.
    public func performMenuPath(
        _ request: MenuPathRequest,
        adapter: any BackgroundSurfaceAdapter
    ) async -> NativeInputOutcome {
        guard !busy else { return .refused(.busy) }
        busy = true
        defer { busy = false }

        let validatedPath: [String]
        switch request.validate() {
        case .success(let path): validatedPath = path
        case .failure(let err): return .refused(err)
        }
        if let err = validateContext(expected: request.target, adapter: adapter) {
            return .refused(err)
        }
        guard let menuBar = adapter.readMenuBar() else {
            return .refused(.unsupportedControl("Menu bar unavailable on target window."))
        }
        let leaf: BackgroundMenuNode
        switch BackgroundMenuNavigator.resolve(path: validatedPath, in: menuBar, requireEnabled: request.requireEnabled) {
        case .success(let node): leaf = node
        case .failure(let err): return .refused(err)
        }
        if let err = validateContext(expected: request.target, adapter: adapter) {
            return .refused(err)
        }
        if let authority, !authority.commitWrite() {
            return .refused(.authorityRevoked)
        }
        guard adapter.pressMenuItem(id: leaf.id) else {
            return .interrupted(.readbackMismatch("Menu item press failed for '\(leaf.title)'."),
                                stepsExecuted: 1, releasedInputs: 0)
        }
        if let err = validateContext(expected: request.target, adapter: adapter) {
            return .interrupted(err, stepsExecuted: 1, releasedInputs: 0)
        }

        if let expectedReadback = request.expectedReadbackTitle ?? leaf.inverseTitle {
            guard let postMenuBar = adapter.readMenuBar() else {
                return .interrupted(.readbackMismatch("Post-menu readback unavailable."),
                                    stepsExecuted: 1, releasedInputs: 0)
            }
            var readbackPath = validatedPath
            readbackPath[readbackPath.count - 1] = expectedReadback
            guard case .success = BackgroundMenuNavigator.resolve(path: readbackPath, in: postMenuBar, requireEnabled: false) else {
                return .interrupted(.readbackMismatch("Expected inverse menu item '\(expectedReadback)' not observed after press."),
                                    stepsExecuted: 1, releasedInputs: 0)
            }
        }
        authority?.verified()
        return .verifiedSuccess("Background menu path '\(validatedPath.joined(separator: " -> "))' verified")
    }
}

/// Live macOS AX adapter for `BackgroundExecutor`. Never uses process-only (`pid`-only) fallback
/// or foreground activation: every read/write is gated on a strictly bound AX window & document.
@MainActor
public final class LiveAXBackgroundSurfaceAdapter: BackgroundSurfaceAdapter {
    private let expectedPID: pid_t
    private let expectedBundleID: String
    private let expectedWindowID: UInt32
    private let window: AXUIElement
    private let root: AXUIElement
    private let authority: LiveExecutionAuthority
    private var scrollbarHandles: [String: AXUIElement] = [:]
    private var editorHandles: [String: AXUIElement] = [:]
    private var menuHandles: [String: AXUIElement] = [:]

    public init?(
        pid: pid_t,
        bundleID: String,
        windowID: UInt32,
        window: AXUIElement,
        authority: LiveExecutionAuthority
    ) {
        guard pid > 0, windowID > 0, !bundleID.isEmpty,
              CapturePrivacyFilter().allowsWindow(bundleID: bundleID),
              AXIsProcessTrusted() else { return nil }
        self.expectedPID = pid
        self.expectedBundleID = bundleID
        self.expectedWindowID = windowID
        self.window = window
        self.root = AXUIElementCreateApplication(pid)
        self.authority = authority
        AXUIElementSetMessagingTimeout(root, 0.15)
    }

    public func currentTargetIdentity() -> InputTargetIdentity? {
        guard let app = NSRunningApplication(processIdentifier: expectedPID),
              !app.isTerminated, app.bundleIdentifier == expectedBundleID,
              let focusedWin = root.element(kAXFocusedWindowAttribute) ?? root.element(kAXMainWindowAttribute),
              CFEqual(focusedWin, window),
              let bounds = AXTreeCrawler.frameAttribute(window), !bounds.isEmpty,
              let resolvedWindowID = Self.resolveWindowID(pid: expectedPID, bounds: bounds),
              resolvedWindowID == expectedWindowID else {
            return nil
        }
        let rawDoc = window.string(kAXDocumentAttribute)
        let docPath = rawDoc.isEmpty ? nil : rawDoc
        let displays = WindowDisplay.currentDisplayGeometries()
        let displayID = DisplayGeometry.containing(windowBounds: bounds, in: displays)?.id
        return InputTargetIdentity(
            bundleID: expectedBundleID,
            pid: expectedPID,
            windowID: resolvedWindowID,
            windowBounds: bounds,
            documentPath: docPath,
            browserProfileID: nil,
            displayID: displayID
        )
    }

    public func isTargetModalOrObscured() -> Bool {
        if window.bool(kAXModalAttribute) == true || window.bool(kAXMinimizedAttribute) == true {
            return true
        }
        if let sheets = window.read("AXSheets") as? [AXUIElement], !sheets.isEmpty {
            return true
        }
        if let focused = root.element(kAXFocusedUIElementAttribute), focused.sensitive {
            return true
        }
        return false
    }

    public func readScrollbars() -> [BackgroundScrollState] {
        scrollbarHandles.removeAll()
        var out: [BackgroundScrollState] = []
        var stack = [window]
        var remaining = 160
        while let node = stack.popLast(), remaining > 0 {
            remaining -= 1
            if node.string(kAXRoleAttribute) == kAXScrollBarRole {
                let orientation = node.string(kAXOrientationAttribute) == kAXHorizontalOrientationValue
                    ? "horizontal" : "vertical"
                let minVal = (node.read(kAXMinValueAttribute) as? NSNumber)?.doubleValue ?? 0.0
                let maxVal = (node.read(kAXMaxValueAttribute) as? NSNumber)?.doubleValue ?? 1.0
                if let val = (node.read(kAXValueAttribute) as? NSNumber)?.doubleValue {
                    let id = "ax-scroll-\(out.count)"
                    scrollbarHandles[id] = node
                    out.append(BackgroundScrollState(
                        id: id,
                        orientation: orientation,
                        minimum: minVal,
                        maximum: maxVal,
                        value: val,
                        enabled: node.bool(kAXEnabledAttribute) != false,
                        isSecure: node.sensitive
                    ))
                }
            } else if let children = node.read(kAXChildrenAttribute) as? [AXUIElement] {
                stack.append(contentsOf: children.prefix(remaining))
            }
        }
        return out
    }

    public func setScrollbarValue(id: String, value: Double) -> Bool {
        guard let handle = scrollbarHandles[id], !handle.sensitive else { return false }
        return handle.set(kAXValueAttribute, NSNumber(value: value), authority: authority)
    }

    public func readFocusedEditor() -> BackgroundEditorState? {
        editorHandles.removeAll()
        guard let field = root.element(kAXFocusedUIElementAttribute),
              field.element(kAXWindowAttribute) == window,
              field.editable,
              let value = field.read(kAXValueAttribute) as? String,
              let selection = field.selectedRange else { return nil }
        let id = "ax-editor"
        editorHandles[id] = field
        return BackgroundEditorState(
            id: id,
            role: field.string(kAXRoleAttribute),
            value: value,
            selectedRange: selection,
            enabled: field.bool(kAXEnabledAttribute) != false,
            isSecure: field.sensitive,
            isFocusedInTargetWindow: true
        )
    }

    public func setEditorSelection(id: String, range: NSRange) -> Bool {
        guard let field = editorHandles[id], field.editable else { return false }
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let encoded = AXValueCreate(.cfRange, &cfRange) else { return false }
        return field.set(kAXSelectedTextRangeAttribute, encoded, authority: authority)
    }

    public func readMenuBar() -> BackgroundMenuNode? {
        menuHandles.removeAll()
        guard let bar = root.element(kAXMenuBarAttribute) else { return nil }
        var counter = 0
        func build(_ element: AXUIElement, depth: Int) -> BackgroundMenuNode {
            counter += 1
            let id = "ax-menu-\(counter)"
            menuHandles[id] = element
            let title = element.rawLabel
            let role = element.string(kAXRoleAttribute)
            let enabled = element.bool(kAXEnabledAttribute) != false
            let secure = element.sensitive
            var childrenNodes: [BackgroundMenuNode] = []
            if depth < MenuPathRequest.maxDepth + 2,
               let rawChildren = element.read(kAXChildrenAttribute) as? [AXUIElement] {
                for child in rawChildren.prefix(BackgroundMenuNavigator.maxSiblingsPerLevel) {
                    childrenNodes.append(build(child, depth: depth + 1))
                }
            }
            return BackgroundMenuNode(
                id: id,
                title: title,
                role: role,
                enabled: enabled,
                isSecure: secure,
                inverseTitle: AXPresentationPolicy.inverseTitle(title),
                children: childrenNodes
            )
        }
        return build(bar, depth: 0)
    }

    public func pressMenuItem(id: String) -> Bool {
        guard let item = menuHandles[id], !item.sensitive,
              item.bool(kAXEnabledAttribute) != false else { return false }
        return authority.commitWrite() && AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    private static func resolveWindowID(pid: pid_t, bounds: CGRect) -> UInt32? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let matching = rows.compactMap { row -> UInt32? in
            guard row[kCGWindowOwnerPID as String] as? pid_t == pid,
                  row[kCGWindowLayer as String] as? Int == 0,
                  let num = row[kCGWindowNumber as String] as? UInt32, num != 0,
                  let dict = row[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: dict as CFDictionary),
                  WindowPlacement.matches(rect, bounds) else { return nil }
            return num
        }
        return matching.count == 1 ? matching.first : nil
    }
}
