import Foundation
@testable import CanopyBrainClient

// In-memory adapter exercises the legacy input fixtures without shipping an AX writer.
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
