import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Live macOS CoreGraphics input driver with smooth cursor interpolation, bounded target-bound
/// smooth scroll, drag-and-drop, chord dispatch, guaranteed emergency release of held inputs,
/// and global Esc×2 kill-switch monitoring.
@MainActor
public final class LiveCGEventDriver {
    public static let defaultMagicTag: Int64 = 0x4341_4E4F_5059 // "CANOPY"

    private var tracker = HeldInputTracker()
    private var releasedEarly = 0
    private var canvasOperationInFlight = false
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    public var escapeMonitorsInstalled: Bool { globalKeyMonitor != nil && localKeyMonitor != nil }
    private var lastEscTimeMs: Double = 0
    private let transport: any NativeEventTransport
    public let magicTag: Int64
    private let stepSleepMs: UInt64
    private let approachTarget: Bool

    public init(
        transport: (any NativeEventTransport)? = nil,
        magicTag: Int64 = defaultMagicTag,
        stepSleepMs: UInt64 = 16,
        approachTarget: Bool = true
    ) {
        self.transport = transport ?? LiveCGEventTransport()
        self.magicTag = magicTag
        self.stepSleepMs = stepSleepMs
        self.approachTarget = approachTarget
    }

    /// Computes smooth ease-out cursor trajectory points from `start` to `end` based on `speed`.
    public static func interpolatePoints(
        from start: CGPoint,
        to end: CGPoint,
        speed: CursorSpeedPreset
    ) -> [CGPoint] {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let dist = hypot(dx, dy)
        guard dist > 2.0 else { return [end] }
        let duration = max(0.04, min(0.65, dist / speed.pointsPerSecond))
        let steps = max(2, Int((duration * 60.0).rounded()))
        return (1...steps).map { i in
            let t = Double(i) / Double(steps)
            let eased = 1.0 - pow(1.0 - t, 3.0) // cubic ease-out
            return CGPoint(x: start.x + dx * eased, y: start.y + dy * eased)
        }
    }

    /// Moves the macOS cursor smoothly and clicks at normalized `[0.0, 1.0]` screen coordinates.
    public func clickNormalized(
        nx: Double,
        ny: Double,
        doubleClick: Bool = false,
        speed: CursorSpeedPreset = .standard,
        paceSleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let target = CGPoint(
            x: screen.frame.minX + nx.clamped(to: 0.0...1.0) * screen.frame.width,
            y: screen.frame.minY + ny.clamped(to: 0.0...1.0) * screen.frame.height
        )
        let current = transport.currentCursorLocation() ?? target
        for pt in Self.interpolatePoints(from: current, to: target, speed: speed) {
            transport.post(.mouseMoved(point: pt, tag: magicTag))
            if stepSleepMs > 0 { try? await Task.sleep(for: .milliseconds(stepSleepMs)) }
        }
        guard await speed.pauseBeforeAction(using: paceSleep) else { return }

        let clicks = doubleClick ? 2 : 1
        for clickIndex in 1...clicks {
            tracker.mouseDown("left")
            transport.post(.mouseDown(button: "left", point: target, clickState: Int64(clickIndex), tag: magicTag))
            postMouseUp(button: "left", point: target, clickState: Int64(clickIndex), flagsRaw: 0)
            if doubleClick && clickIndex == 1 && stepSleepMs > 0 {
                try? await Task.sleep(for: .milliseconds(45))
            }
        }
    }

    /// Dispatches a key chord string (e.g. `"cmd+k"`, `"return"`) via CGEvent.
    public func sendChord(_ chord: String) -> Bool {
        guard let spec = MacKeyMapper.parseChord(chord) else { return false }
        tracker.keyDown(spec.keyCode)
        transport.post(.keyDown(keyCode: spec.keyCode, flagsRaw: spec.flags.rawValue, tag: magicTag))
        if tracker.keyUp(spec.keyCode) {
            transport.post(.keyUp(keyCode: spec.keyCode, flagsRaw: spec.flags.rawValue, tag: magicTag))
        }
        return true
    }

    /// Types Unicode text (supporting English, Hindi Devanagari, and symbols) via CGEvent.
    public func typeUnicode(_ text: String) {
        for scalar in text.utf16 {
            transport.post(.unicodeScalar(utf16: scalar, keyDown: true, tag: magicTag))
            transport.post(.unicodeScalar(utf16: scalar, keyDown: false, tag: magicTag))
        }
    }

    // MARK: - Modifier Helper & Complex Mouse/Keyboard Primitives

    /// Every key is its own write. False means authority ended and nothing more may be pressed.
    private func pressModifiers(_ canonical: [String], flags: CGEventFlags, authority: LiveExecutionAuthority?) -> Bool {
        for mod in canonical {
            guard let code = MacKeyMapper.modifierKeyCodes[mod] else { return false }
            guard !Task.isCancelled, authority?.commitWrite() != false else { return false }
            tracker.keyDown(code)
            transport.post(.keyDown(keyCode: code, flagsRaw: flags.rawValue, tag: magicTag))
        }
        return true
    }

    private func releaseModifiers(_ canonical: [String]) {
        for mod in canonical.reversed() {
            if let code = MacKeyMapper.modifierKeyCodes[mod], tracker.keyUp(code) {
                transport.post(.keyUp(keyCode: code, flagsRaw: 0, tag: magicTag))
            }
        }
    }

    private func postMouseDown(button: String, point: CGPoint, clickState: Int64, flagsRaw: UInt64) {
        if flagsRaw == 0 {
            transport.post(.mouseDown(button: button, point: point, clickState: clickState, tag: magicTag))
        } else {
            transport.post(.mouseDownModified(button: button, point: point, clickState: clickState, flagsRaw: flagsRaw, tag: magicTag))
        }
    }

    private func postMouseDragged(button: String, point: CGPoint, flagsRaw: UInt64) {
        if flagsRaw == 0 {
            transport.post(.mouseDragged(button: button, point: point, tag: magicTag))
        } else {
            transport.post(.mouseDraggedModified(button: button, point: point, flagsRaw: flagsRaw, tag: magicTag))
        }
    }

    /// Does nothing if Stop already lifted the button.
    private func postMouseUp(button: String, point: CGPoint, clickState: Int64, flagsRaw: UInt64) {
        guard tracker.mouseUp(button) else { return }
        if flagsRaw == 0 {
            transport.post(.mouseUp(button: button, point: point, clickState: clickState, tag: magicTag))
        } else {
            transport.post(.mouseUpModified(button: button, point: point, clickState: clickState, flagsRaw: flagsRaw, tag: magicTag))
        }
    }

    private func postScrollWheel(dx: Int32, dy: Int32, point: CGPoint?, flagsRaw: UInt64) {
        if flagsRaw == 0 {
            transport.post(.scrollWheel(dx: dx, dy: dy, point: point, tag: magicTag))
        } else {
            transport.post(.scrollWheelModified(dx: dx, dy: dy, point: point, flagsRaw: flagsRaw, tag: magicTag))
        }
    }

    /// Performs a bounded, target-bound click supporting left/right/middle buttons,
    /// single/double/triple click, and keyboard modifiers (`cmd+click`, `shift+click`, `alt+click`, `ctrl+click`).
    public func click(
        _ request: MouseClickRequest,
        authority: LiveExecutionAuthority? = nil,
        verifyTarget: @MainActor () -> InputTargetIdentity?,
        verifyReadback: (@MainActor () -> DragDropReadback)? = nil
    ) async -> NativeInputOutcome {
        let parsedMods: (flags: CGEventFlags, canonicalModifiers: [String])
        switch request.validate() {
        case .success(let mods): parsedMods = mods
        case .failure(let err): return .refused(err)
        }
        if let authority {
            guard authority.mode == .drive else {
                return .refused(.requiresDriveMode("Pointer click requires Drive mode."))
            }
            guard authority.isActive else { return .refused(.authorityRevoked) }
        }
        guard let initial = verifyTarget() else {
            return .refused(.targetMismatch("Bound target window is unavailable."))
        }
        if let mismatch = request.target.validateMatch(against: initial) {
            return .refused(mismatch)
        }

        let current = transport.currentCursorLocation() ?? request.point
        for pt in Self.interpolatePoints(from: current, to: request.point, speed: request.speed) where approachTarget {
            guard !Task.isCancelled, authority?.isActive != false,
                  let live = verifyTarget(), request.target.validateMatch(against: live) == nil else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: released)
            }
            transport.post(.mouseMoved(point: pt, tag: magicTag))
            if stepSleepMs > 0 { try? await Task.sleep(for: .milliseconds(stepSleepMs)) }
        }

        if stepSleepMs > 0 {
            guard await request.speed.pauseBeforeAction() else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: released)
            }
        }
        guard !Task.isCancelled, authority?.isActive != false else {
            return .refused(.authorityRevoked)
        }
        guard let livePre = verifyTarget() else {
            return .refused(.targetMismatch("Bound target window disappeared before click."))
        }
        if let mismatch = request.target.validateMatch(against: livePre) {
            return .refused(mismatch)
        }
        if let authority, !authority.commitWrite() {
            return .refused(.authorityRevoked)
        }

        let flagsRaw = parsedMods.flags.rawValue
        guard pressModifiers(parsedMods.canonicalModifiers, flags: parsedMods.flags, authority: authority) else {
            return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: settleHeldInputs())
        }

        var executed = 0
        for clickIndex in 1...request.clickCount {
            guard !Task.isCancelled, authority?.isActive != false else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }
            guard let live = verifyTarget() else {
                let released = settleHeldInputs()
                return .interrupted(.targetMismatch("Target window disappeared mid-click."),
                                    stepsExecuted: executed, releasedInputs: released)
            }
            if let mismatch = request.target.validateMatch(against: live) {
                let released = settleHeldInputs()
                return .interrupted(mismatch, stepsExecuted: executed, releasedInputs: released)
            }
            guard !Task.isCancelled, authority?.isActive != false else {
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: settleHeldInputs())
            }
            tracker.mouseDown(request.button)
            postMouseDown(button: request.button, point: request.point, clickState: Int64(clickIndex), flagsRaw: flagsRaw)
            postMouseUp(button: request.button, point: request.point, clickState: Int64(clickIndex), flagsRaw: flagsRaw)
            executed += 1
            if clickIndex < request.clickCount && stepSleepMs > 0 {
                try? await Task.sleep(for: .milliseconds(45))
            }
        }

        if !parsedMods.canonicalModifiers.isEmpty {
            releaseModifiers(parsedMods.canonicalModifiers)
        }

        if let verifyReadback {
            switch verifyReadback() {
            case .verified(let proof):
                return .verifiedSuccess(proof, steps: executed)
            case .mismatch(let reason):
                return .interrupted(.readbackMismatch(reason), stepsExecuted: executed, releasedInputs: 0)
            case .unchanged:
                if request.requireVerification {
                    return .interrupted(.readbackMismatch("Click did not produce the expected readback state."),
                                        stepsExecuted: executed, releasedInputs: 0)
                }
            }
        }

        let modDesc = parsedMods.canonicalModifiers.isEmpty ? "" : parsedMods.canonicalModifiers.joined(separator: "+") + "+"
        return .dispatched("Drive \(modDesc)\(request.button) click x\(executed) dispatched", steps: executed)
    }

    // MARK: - Bounded Target-Bound Drive Primitives

    /// Performs bounded, eased smooth scrolling (optionally with modifier chord, e.g. `cmd+scroll`)
    /// anchored inside the verified target window.
    public func smoothScroll(
        _ request: SmoothScrollRequest,
        authority: LiveExecutionAuthority? = nil,
        verifyTarget: @MainActor () -> InputTargetIdentity?
    ) async -> NativeInputOutcome {
        if case .failure(let error) = request.validate() {
            return .refused(error)
        }
        guard let parsedMods = MacKeyMapper.parseModifiers(request.modifiers) else {
            return .refused(.unsupportedControl("Unsupported scroll modifier keys."))
        }
        if let authority {
            guard authority.mode == .drive else {
                return .refused(.requiresDriveMode("CGEvent smooth scroll requires Drive mode."))
            }
            guard authority.isActive else { return .refused(.authorityRevoked) }
        }
        guard let initial = verifyTarget() else {
            return .refused(.targetMismatch("Bound target window is unavailable."))
        }
        if let mismatch = request.target.validateMatch(against: initial) {
            return .refused(mismatch)
        }

        let anchor = request.anchorPoint ?? CGPoint(
            x: request.target.windowBounds.midX,
            y: request.target.windowBounds.midY
        )
        guard request.target.windowBounds.contains(anchor) else {
            return .refused(.invalidBounds("Scroll anchor point outside target window."))
        }

        let deltas = SmoothScrollRequest.stepDeltas(dx: request.dx, dy: request.dy, steps: request.steps, roundToIntegers: true)
        let baseStepDelayMs = UInt64(request.durationMs / max(1, deltas.count))
        let pacedStepDelayMs = max(baseStepDelayMs, request.speed.scrollStepDelayMs)
        let perStepDelayMs = stepSleepMs == 0 ? 0 : min(pacedStepDelayMs, 100)
        if stepSleepMs > 0, !(await request.speed.pauseBeforeAction()) {
            let released = settleHeldInputs()
            return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: released)
        }
        guard !Task.isCancelled, authority?.isActive != false else {
            let released = settleHeldInputs()
            return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: released)
        }
        var executed = 0
        let flagsRaw = parsedMods.flags.rawValue
        var modifiersHeld = false

        for (stepIndex, delta) in deltas.enumerated() {
            guard !Task.isCancelled else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }
            if let authority, !authority.isActive {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }
            guard let liveTarget = verifyTarget() else {
                let released = settleHeldInputs()
                return .interrupted(.windowIdentityMismatch("Target window disappeared during smooth scroll."),
                                    stepsExecuted: executed, releasedInputs: released)
            }
            if let mismatch = request.target.validateMatch(against: liveTarget) {
                let released = settleHeldInputs()
                return .interrupted(mismatch, stepsExecuted: executed, releasedInputs: released)
            }
            if let authority, !authority.commitWrite() {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }
            if !modifiersHeld && !parsedMods.canonical.isEmpty {
                guard pressModifiers(parsedMods.canonical, flags: parsedMods.flags, authority: authority) else {
                    return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: settleHeldInputs())
                }
                modifiersHeld = true
            }

            guard !Task.isCancelled, authority?.isActive != false else {
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: settleHeldInputs())
            }
            postScrollWheel(
                dx: Int32(delta.dx.rounded()),
                dy: Int32(delta.dy.rounded()),
                point: anchor,
                flagsRaw: flagsRaw
            )
            executed += 1
            if perStepDelayMs > 0 && stepIndex + 1 < deltas.count {
                try? await Task.sleep(for: .milliseconds(perStepDelayMs))
            }
        }
        if modifiersHeld {
            releaseModifiers(parsedMods.canonical)
        }
        let modPrefix = parsedMods.canonical.isEmpty ? "" : parsedMods.canonical.joined(separator: "+") + " "
        return .dispatched("Drive \(modPrefix)smooth scroll dispatched \(executed) steps", steps: executed)
    }

    /// Performs bounded, target-bound same-window, cross-window, or cross-application drag-and-drop
    /// in Drive mode with modifier support, safety gates, per-step authority and source/destination
    /// window identity checks, optional independent readback verification, and guaranteed cleanup.
    public func dragAndDrop(
        _ request: DragAndDropRequest,
        authority: LiveExecutionAuthority? = nil,
        verifySourceTarget: @MainActor () -> InputTargetIdentity?,
        verifyDestinationTarget: (@MainActor () -> InputTargetIdentity?)? = nil,
        confirm: ((String) async -> Bool)? = nil,
        verifyUnobscured: (@MainActor (CGPoint, InputTargetIdentity) -> Bool)? = nil,
        verifyReadback: (@MainActor () async -> DragDropReadback)? = nil
    ) async -> NativeInputOutcome {
        if case .failure(let error) = request.validate() {
            return .refused(error)
        }
        guard let parsedMods = MacKeyMapper.parseModifiers(request.modifiers) else {
            return .refused(.unsupportedControl("Unsupported drag modifier keys."))
        }
        if let authority {
            guard authority.mode == .drive else {
                return .refused(.requiresDriveMode("Pointer drag-and-drop requires Drive mode."))
            }
            guard authority.isActive else { return .refused(.authorityRevoked) }
        }

        // Cross-window / cross-application safety gate.
        let risk = CrossDragSafetyPolicy.evaluate(request, confirmationsEnabled: confirm != nil)
        switch risk {
        case .refuse(let reason):
            return .refused(.unsafeOperation(reason))
        case .ask(let reason):
            guard let confirm else {
                return .refused(.unsafeOperation(reason + " Canopy must ask first, and approvals are turned off."))
            }
            guard await confirm(reason) else {
                return .refused(.unsafeOperation("You did not approve this drag-and-drop step."))
            }
        case .run:
            break
        }

        func checkEndpoints() -> NativeInputError? {
            guard let src = verifySourceTarget() else {
                return .targetMismatch("Source window is unavailable.")
            }
            if let err = request.sourceTarget.validateMatch(against: src) { return err }
            let dst: InputTargetIdentity
            if request.isCrossWindow || verifyDestinationTarget != nil {
                guard let resolvedDst = verifyDestinationTarget?() ?? (request.isCrossWindow ? nil : src) else {
                    return .targetMismatch("Destination window is unavailable.")
                }
                dst = resolvedDst
            } else {
                dst = src
            }
            if let err = request.destinationTarget.validateMatch(against: dst) { return err }
            if let verifyUnobscured {
                guard verifyUnobscured(request.startPoint, src) else {
                    return .modalOrSecureBlocked("Source drag point is obscured by another window.")
                }
                guard verifyUnobscured(request.endPoint, dst) else {
                    return .modalOrSecureBlocked("Destination drop point is obscured by another window.")
                }
            }
            return nil
        }

        if let err = checkEndpoints() { return .refused(err) }

        let currentCursor = transport.currentCursorLocation() ?? request.startPoint
        for pt in Self.interpolatePoints(from: currentCursor, to: request.startPoint, speed: request.speed) where approachTarget {
            guard !Task.isCancelled, authority?.isActive != false, checkEndpoints() == nil else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: released)
            }
            transport.post(.mouseMoved(point: pt, tag: magicTag))
            if stepSleepMs > 0 { try? await Task.sleep(for: .milliseconds(stepSleepMs)) }
        }

        if stepSleepMs > 0 {
            guard await request.speed.pauseBeforeAction() else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: released)
            }
        }
        if let err = checkEndpoints() { return .refused(err) }
        guard !Task.isCancelled, authority?.isActive != false else {
            return .refused(.authorityRevoked)
        }
        if let authority, !authority.commitWrite() {
            return .refused(.authorityRevoked)
        }

        let flagsRaw = parsedMods.flags.rawValue
        guard pressModifiers(parsedMods.canonical, flags: parsedMods.flags, authority: authority) else {
            return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: settleHeldInputs())
        }

        guard !Task.isCancelled, authority?.isActive != false else {
            return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: settleHeldInputs())
        }
        tracker.mouseDown(request.button)
        postMouseDown(button: request.button, point: request.startPoint, clickState: 1, flagsRaw: flagsRaw)
        var steps = 1

        if stepSleepMs > 0 && request.holdBeforeDragMs > 0 {
            try? await Task.sleep(for: .milliseconds(UInt64(request.holdBeforeDragMs)))
        }

        for pt in request.trajectoryPoints() {
            guard !Task.isCancelled, authority?.isActive != false else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: steps, releasedInputs: released)
            }
            if let err = checkEndpoints() {
                let released = settleHeldInputs()
                return .interrupted(err, stepsExecuted: steps, releasedInputs: released)
            }
            guard !Task.isCancelled, authority?.isActive != false else {
                return .interrupted(.authorityRevoked, stepsExecuted: steps, releasedInputs: settleHeldInputs())
            }
            postMouseDragged(button: request.button, point: pt, flagsRaw: flagsRaw)
            steps += 1
            if stepSleepMs > 0 { try? await Task.sleep(for: .milliseconds(stepSleepMs)) }
        }

        if stepSleepMs > 0 && request.holdBeforeDropMs > 0 {
            try? await Task.sleep(for: .milliseconds(UInt64(request.holdBeforeDropMs)))
        }
        guard !Task.isCancelled, authority?.isActive != false else {
            let released = settleHeldInputs()
            return .interrupted(.authorityRevoked, stepsExecuted: steps, releasedInputs: released)
        }
        if let err = checkEndpoints() {
            let released = settleHeldInputs()
            return .interrupted(err, stepsExecuted: steps, releasedInputs: released)
        }

        guard !Task.isCancelled, authority?.isActive != false else {
            return .interrupted(.authorityRevoked, stepsExecuted: steps, releasedInputs: settleHeldInputs())
        }
        postMouseUp(button: request.button, point: request.endPoint, clickState: 1, flagsRaw: flagsRaw)
        if !parsedMods.canonical.isEmpty {
            releaseModifiers(parsedMods.canonical)
        }
        steps += 1

        if let verifyReadback {
            switch await verifyReadback() {
            case .verified(let proof):
                return .verifiedSuccess(proof, steps: steps)
            case .mismatch(let reason):
                return .interrupted(.readbackMismatch(reason), stepsExecuted: steps, releasedInputs: 0)
            case .unchanged:
                if request.requireVerification {
                    return .interrupted(.readbackMismatch("Drag-and-drop readback detected no expected change."),
                                        stepsExecuted: steps, releasedInputs: 0)
                }
            }
        }
        let scopeDesc = request.isCrossApplication ? "cross-app" : (request.isCrossWindow ? "cross-window" : "Drive")
        return .dispatched("\(scopeDesc) drag-and-drop sent across \(steps) steps", steps: steps)
    }

    // MARK: - General Visual / Coordinate Control Execution

    /// Executes a visual/coordinate operation on an inaccessible or custom-rendered element
    /// after strict frame/bounds/display/occlusion/AX-first verification and explicit user approval.
    public func performVisualCoordinate(
        _ request: VisualCoordinateRequest,
        authority: LiveExecutionAuthority,
        displays: [WindowDisplay],
        sampleSnapshot: @MainActor () -> VisualTargetVerificationSnapshot?,
        confirm: ((String) async -> Bool)?,
        verifyReadback: (@MainActor () -> DragDropReadback)? = nil,
        displaySelector: String? = nil,
        displaysProvider: (@MainActor () -> [WindowDisplay])? = nil,
        allowAppearanceChangeAfterWrite: Bool = false,
        refreshMovement: (@MainActor () async -> Bool)? = nil
    ) async -> NativeInputOutcome {
        guard authority.mode == .drive else {
            return .refused(.requiresDriveMode("Visual coordinate control requires Drive mode."))
        }
        guard authority.isActive, !Task.isCancelled else {
            return .refused(.authorityRevoked)
        }
        guard let beforeSnapshot = sampleSnapshot() else {
            return .refused(.targetMismatch("Visual target snapshot is unavailable."))
        }
        let preResolution: VisualCoordinateResolution
        switch VisualCoordinateValidator.validate(request, against: beforeSnapshot, displays: displays) {
        case .success(let res): preResolution = res
        case .failure(let err): return .refused(err)
        }

        let risk = ActionRisk.visualCoordinate(
            bundle: request.scope.bundle,
            description: request.targetDescription,
            operation: request.operation,
            hasSensitiveWord: !WindowCaptureScope.allowsText(request.targetDescription),
            isSecure: beforeSnapshot.hasSecureControlInWindow || beforeSnapshot.hitAccessibleIsSecure
        )
        switch risk {
        case .refuse(let reason):
            return .refused(.unsafeOperation(reason))
        case .ask(let reason):
            guard let confirm else {
                return .refused(.unsafeOperation(reason + " Canopy must ask first, and approvals are turned off."))
            }
            guard await confirm(reason) else {
                return .refused(.unsafeOperation("You did not approve this visual coordinate action."))
            }
        case .run:
            break
        }

        // Re-verify snapshot, frame, occlusion, and bounds immediately after approval.
        guard !Task.isCancelled, authority.isActive else {
            return .refused(.authorityRevoked)
        }
        guard let afterSnapshot = sampleSnapshot() else {
            return .refused(.targetMismatch("Target disappeared after approval."))
        }
        let postResolution: VisualCoordinateResolution
        switch VisualCoordinateValidator.validate(request, against: afterSnapshot, displays: displays) {
        case .success(let res): postResolution = res
        case .failure(let err): return .refused(err)
        }
        guard postResolution == preResolution else {
            return .refused(.windowBoundsChanged("Visual coordinate target shifted after approval."))
        }

        let targetIdentity = InputTargetIdentity(
            bundleID: request.scope.bundle,
            pid: request.scope.pid,
            windowID: request.scope.windowID,
            windowBounds: request.scope.bounds,
            displayID: postResolution.display.id,
            captureGeneration: request.captureGeneration
        )
        func verifyLiveTarget() -> InputTargetIdentity? {
            guard let snap = sampleSnapshot(),
                  case .success = VisualCoordinateValidator.validate(request, against: snap, displays: displays,
                    verifyAppearance: !allowAppearanceChangeAfterWrite || !authority.hasUnresolvedWrite) else {
                return nil
            }
            return targetIdentity
        }

        switch request.operation {
        case .move:
            guard let refreshMovement, let revision = authority.activeRevision,
                  !authority.hasUnresolvedWrite else {
                return .refused(.targetMismatch("Fresh movement observations are required."))
            }
            let goal = postResolution.startAXPoint
            let policy = BoundedMotionPolicy()
            var travel = 0.0
            var steps = 0
            var retries = 2
            var previous: CGPoint?
            func active() -> Bool {
                !Task.isCancelled && authority.activeRevision == revision &&
                    authority.stopTimingSnapshot().stopRequestedAt == nil
            }
            func stopped() -> NativeInputOutcome {
                let released = settleHeldInputs()
                return .interrupted(.targetMismatch("Movement stopped before confirmed arrival."),
                                    stepsExecuted: steps, releasedInputs: released)
            }
            while active() {
                // Always suspend between events, even with a cached observation.
                await Task.yield()
                guard active() else { return stopped() }
                guard await refreshMovement() else {
                    guard active(), retries > 0 else { return stopped() }
                    retries -= 1
                    continue
                }
                guard active(), let snapshot = sampleSnapshot(),
                      case .success(let resolved) = VisualCoordinateValidator.validate(
                        request, against: snapshot, displays: displays),
                      resolved == postResolution, let cursor = transport.currentCursorLocation(),
                      request.scope.bounds.contains(cursor), resolved.display.containsPointSafely(cursor),
                      active() else { return stopped() }
                let dx = goal.x - cursor.x, dy = goal.y - cursor.y
                let remaining = hypot(dx, dy)
                // Small delivery error can be corrected. Large unexpected motion is takeover.
                if let previous {
                    let drift = hypot(previous.x - cursor.x, previous.y - cursor.y)
                    guard drift <= 8 else { return stopped() }
                    travel += drift
                }
                guard remaining.isFinite, travel + remaining <= policy.maxTotalMotionPt else { return stopped() }
                if previous == goal && remaining <= 0.5 {
                    return .dispatched("Visual pointer moved to verified coordinate", steps: steps)
                }
                guard steps < 32 else { return stopped() }
                let stride = policy.maxStepDeltaPt - 0.001 // Leave room for rounding on diagonals.
                let next = remaining <= stride ? goal :
                    CGPoint(x: cursor.x + dx * stride / remaining, y: cursor.y + dy * stride / remaining)
                let distance = hypot(next.x - cursor.x, next.y - cursor.y)
                guard LocalMovementDecisionEngine.permitsStep(from: cursor, to: next, traveled: travel,
                        bounds: request.scope.bounds, policy: policy),
                      resolved.display.containsPointSafely(next),
                      active(), authority.commitWrite() else { return stopped() }
                transport.post(.mouseMoved(point: next, tag: magicTag))
                previous = next
                travel += distance
                steps += 1
            }
            return stopped()

        case .click(let button, let clickCount, let modifiers):
            if let displaySelector, let displaysProvider {
                let displayRequest = DisplayTargetedClickRequest(
                    selector: displaySelector, target: targetIdentity, coordinate: .axPoint(postResolution.startAXPoint),
                    button: button, clickCount: clickCount, modifiers: modifiers,
                    expectedTopologyRevision: WindowDisplay.topologyRevision(for: displays),
                    requireVerification: request.requireVerification)
                return await clickOnDisplay(displayRequest, displaysProvider: displaysProvider, authority: authority,
                                            verifyTarget: { verifyLiveTarget() }, verifyReadback: verifyReadback)
            }
            let clickReq = MouseClickRequest(
                target: targetIdentity,
                point: postResolution.startAXPoint,
                button: button,
                clickCount: clickCount,
                modifiers: modifiers,
                requireVerification: request.requireVerification
            )
            return await click(
                clickReq,
                authority: authority,
                verifyTarget: { verifyLiveTarget() },
                verifyReadback: verifyReadback
            )

        case .drag(_, let modifiers, let speed):
            guard let endAX = postResolution.endAXPoint else {
                return .refused(.invalidBounds("Visual drag missing end coordinate."))
            }
            let dragReq = DragAndDropRequest(
                sourceTarget: targetIdentity,
                destinationTarget: targetIdentity,
                startPoint: postResolution.startAXPoint,
                endPoint: endAX,
                modifiers: modifiers,
                speed: speed,
                requireVerification: request.requireVerification
            )
            return await dragAndDrop(
                dragReq,
                authority: authority,
                verifySourceTarget: { verifyLiveTarget() },
                verifyReadback: verifyReadback
            )

        case .scroll(let dx, let dy, let steps, let modifiers):
            let scrollReq = SmoothScrollRequest(
                target: targetIdentity,
                dx: dx,
                dy: dy,
                steps: steps,
                anchorPoint: postResolution.startAXPoint,
                modifiers: modifiers
            )
            return await smoothScroll(
                scrollReq,
                authority: authority,
                verifyTarget: { verifyLiveTarget() }
            )
        }
    }

    // MARK: - Canvas Manipulation Execution

    /// Executes bounded canvas primitives (`dragDraw`, `pan`, `zoom`, `resize`, `marqueeSelect`)
    /// strictly inside verified canvas bounds with per-step authority checks and full held-input release on Stop.
    public func performCanvas(
        _ request: CanvasRequest,
        commandID: String? = nil,
        authority: LiveExecutionAuthority,
        displays: [WindowDisplay]? = nil,
        hasSensitiveContent: Bool = false,
        verifyTarget: @MainActor () -> InputTargetIdentity?,
        confirm: ((String) async -> Bool)? = nil,
        verifyReadback: (@MainActor () -> DragDropReadback)? = nil,
        prepareCanvas: @MainActor () async -> Bool = { true },
        postedPoint: @MainActor (CGPoint, Bool) -> Void = { _, _ in },
        verifyPoint: @MainActor (CGPoint) -> Bool = { _ in true }
    ) async -> NativeInputOutcome {
        if case .failure(let err) = request.validate(in: displays) {
            return .refused(err)
        }
        guard authority.mode == .drive else {
            return .refused(.requiresDriveMode("Canvas manipulation requires Drive mode."))
        }
        guard authority.isActive, !Task.isCancelled else {
            return .refused(.authorityRevoked)
        }
        guard !canvasOperationInFlight else {
            return .refused(.unsafeOperation("A canvas operation is already in progress."))
        }
        canvasOperationInFlight = true
        defer { canvasOperationInFlight = false }
        let risk = ActionRisk.canvas(request, hasSensitiveContent: hasSensitiveContent)
        switch risk {
        case .refuse(let reason):
            return .refused(.unsafeOperation(reason))
        case .ask(let reason):
            guard let confirm else {
                return .refused(.unsafeOperation(reason + " Canopy must ask first, and approvals are turned off."))
            }
            guard await confirm(reason) else {
                return .refused(.unsafeOperation("You did not approve this canvas operation."))
            }
        case .run:
            break
        }

        func verifyLive() -> NativeInputError? {
            guard let live = verifyTarget() else {
                return .targetMismatch("Canvas target window is unavailable.")
            }
            return request.surface.target.validateMatch(against: live)
        }
        if let err = verifyLive() { return .refused(err) }

        guard await prepareCanvas(), authority.isActive, !Task.isCancelled else {
            return .refused(.authorityRevoked)
        }
        if let err = verifyLive() { return .refused(err) }

        switch request.operation {
        case .drawStrokes(_, let modifiers, let speed), .dragDraw(_, let modifiers, let speed):
            guard !request.requireVerification || verifyReadback != nil else {
                return .refused(.unsafeOperation("Canvas drawing requires an independent readback."))
            }
            guard let strokes = request.operation.drawingStrokes, authority.strokePlan == nil else {
                return .refused(.unsafeOperation("Another drawing is still in progress."))
            }
            let plan = ActiveStrokePlan(strokes: strokes, safeRect: request.surface.safeRect, commandID: commandID)
            authority.strokePlan = plan
            defer {
                plan.finish()
                authority.strokePlan = nil
            }
            let drawn = await executeRevisableStrokes(
                plan, modifiers: modifiers, speed: speed, authority: authority,
                verifyLive: verifyLive, verifyPoint: verifyPoint, postedPoint: postedPoint)
            guard drawn.ok else { return drawn }
            let steps = drawn.stepsExecuted
            // Every step was sent, so losing the target now leaves the result unknown, not partway.
            guard !Task.isCancelled, authority.isActive, verifyLive() == nil else {
                return .interrupted(.readbackMismatch("The drawing was sent, but its window could not be checked afterwards."),
                                    stepsExecuted: steps, releasedInputs: 0)
            }
            return finalizeCanvasOutcome(
                .dispatched("Canvas drawing dispatched", steps: steps),
                requireVerification: request.requireVerification, verifyReadback: verifyReadback
            )

        case .pan(let start, let end, let mode, let speed):
            switch mode {
            case .spaceDrag:
                let pts = [start] + Self.interpolatePoints(from: start, to: end, speed: speed)
                return await executeCanvasPolylineDrag(
                    points: pts,
                    button: "left",
                    modifiers: [],
                    holdSpace: true,
                    speed: speed,
                    requireVerification: request.requireVerification,
                    label: "Canvas space+drag pan",
                    authority: authority,
                    verifyLive: verifyLive,
                    verifyPoint: verifyPoint,
                    verifyReadback: verifyReadback
                )
            case .middleDrag:
                let pts = [start] + Self.interpolatePoints(from: start, to: end, speed: speed)
                return await executeCanvasPolylineDrag(
                    points: pts,
                    button: "middle",
                    modifiers: [],
                    holdSpace: false,
                    speed: speed,
                    requireVerification: request.requireVerification,
                    label: "Canvas middle-drag pan",
                    authority: authority,
                    verifyLive: verifyLive,
                    verifyPoint: verifyPoint,
                    verifyReadback: verifyReadback
                )
            case .scrollWheel(let steps):
                let scrollReq = SmoothScrollRequest(
                    target: request.surface.target,
                    dx: Double(end.x - start.x),
                    dy: Double(end.y - start.y),
                    steps: steps,
                    anchorPoint: start,
                    speed: speed
                )
                let outcome = await smoothScroll(scrollReq, authority: authority, verifyTarget: verifyTarget)
                return finalizeCanvasOutcome(outcome, requireVerification: request.requireVerification, verifyReadback: verifyReadback)
            }

        case .zoom(let anchor, let delta, let steps, let modifier):
            let scrollReq = SmoothScrollRequest(
                target: request.surface.target,
                dx: 0,
                dy: delta,
                steps: steps,
                anchorPoint: anchor,
                modifiers: [modifier]
            )
            let outcome = await smoothScroll(scrollReq, authority: authority, verifyTarget: verifyTarget)
            return finalizeCanvasOutcome(outcome, requireVerification: request.requireVerification, verifyReadback: verifyReadback)

        case .resize(let handleStart, let handleEnd, let modifiers, let speed):
            let pts = [handleStart] + Self.interpolatePoints(from: handleStart, to: handleEnd, speed: speed)
            return await executeCanvasPolylineDrag(
                points: pts,
                button: "left",
                modifiers: modifiers,
                holdSpace: false,
                speed: speed,
                requireVerification: request.requireVerification,
                label: "Canvas resize",
                authority: authority,
                verifyLive: verifyLive,
                verifyPoint: verifyPoint,
                verifyReadback: verifyReadback
            )

        case .marqueeSelect(let origin, let end, let modifiers, let speed):
            let pts = [origin] + Self.interpolatePoints(from: origin, to: end, speed: speed)
            return await executeCanvasPolylineDrag(
                points: pts,
                button: "left",
                modifiers: modifiers,
                holdSpace: false,
                speed: speed,
                requireVerification: request.requireVerification,
                label: "Canvas marquee select",
                authority: authority,
                verifyLive: verifyLive,
                verifyPoint: verifyPoint,
                verifyReadback: verifyReadback
            )
        }
    }

    private func finalizeCanvasOutcome(
        _ outcome: NativeInputOutcome,
        requireVerification: Bool,
        verifyReadback: (@MainActor () -> DragDropReadback)?
    ) -> NativeInputOutcome {
        guard outcome.ok, let verifyReadback else { return outcome }
        switch verifyReadback() {
        case .verified(let proof):
            return .verifiedSuccess(proof, steps: outcome.stepsExecuted)
        case .mismatch(let reason):
            return .interrupted(.readbackMismatch(reason), stepsExecuted: outcome.stepsExecuted, releasedInputs: 0)
        case .unchanged:
            if requireVerification {
                return .interrupted(.readbackMismatch("Canvas operation did not produce expected readback."),
                                    stepsExecuted: outcome.stepsExecuted, releasedInputs: 0)
            }
            return outcome
        }
    }

    /// Posts an `ActiveStrokePlan` one pen event at a time. Spoken or typed revisions applied to the
    /// plan between events change only ink that has not been posted. Every event re-checks Stop,
    /// takeover, the live target, the canvas hit test and the write fence; any failure releases
    /// every held input before returning.
    private func executeRevisableStrokes(
        _ plan: ActiveStrokePlan,
        modifiers: [String],
        speed: CursorSpeedPreset,
        authority: LiveExecutionAuthority,
        verifyLive: () -> NativeInputError?,
        verifyPoint: (CGPoint) -> Bool,
        postedPoint: (CGPoint, Bool) -> Void
    ) async -> NativeInputOutcome {
        guard let parsedMods = MacKeyMapper.parseModifiers(modifiers) else {
            return .refused(.unsupportedControl("Unsupported canvas modifier keys."))
        }
        let flagsRaw = parsedMods.flags.rawValue
        var steps = 0
        var wrote = false
        func fail(_ error: NativeInputError) -> NativeInputOutcome {
            plan.finish()
            let released = settleHeldInputs()
            guard wrote else { return .refused(error) }
            return .interrupted(error, stepsExecuted: steps, releasedInputs: released)
        }
        func live(_ point: CGPoint) -> NativeInputError? {
            guard !Task.isCancelled, authority.isActive, verifyPoint(point) else { return .authorityRevoked }
            return verifyLive()
        }
        while true {
            let step = plan.next
            switch step {
            case .done:
                guard wrote else { return .refused(.unsafeOperation("Drawing stopped before the first mark.")) }
                return .dispatched("Canvas drawing sent across \(steps) steps", steps: steps)
            case .penDown(let start):
                let revision = plan.revision
                let current = transport.currentCursorLocation() ?? start
                for pt in Self.interpolatePoints(from: current, to: start, speed: speed) where approachTarget {
                    if plan.revision != revision { break }
                    guard !Task.isCancelled, authority.isActive else { return fail(.authorityRevoked) }
                    if let error = verifyLive() { return fail(error) }
                    transport.post(.mouseMoved(point: pt, tag: magicTag))
                    if stepSleepMs > 0 { try? await Task.sleep(for: .milliseconds(stepSleepMs)) }
                }
                if plan.revision != revision { continue }
                if let error = live(start) { return fail(error) }
                for mod in parsedMods.canonical {
                    guard pressModifiers([mod], flags: parsedMods.flags, authority: authority) else {
                        return fail(.authorityRevoked)
                    }
                    wrote = true
                }
                guard authority.commitWrite() else { return fail(.authorityRevoked) }
                wrote = true
                plan.advance(step)
                tracker.mouseDown("left")
                postMouseDown(button: "left", point: start, clickState: 1, flagsRaw: flagsRaw)
                postedPoint(start, true)
                steps += 1
            case .drag(let point):
                if let error = live(point) { return fail(error) }
                guard authority.commitWrite() else { return fail(.authorityRevoked) }
                plan.advance(step)
                postMouseDragged(button: "left", point: point, flagsRaw: flagsRaw)
                postedPoint(point, false)
                steps += 1
                if stepSleepMs > 0 { try? await Task.sleep(for: .milliseconds(stepSleepMs)) }
            case .penUp(let end):
                if let error = live(end) { return fail(error) }
                guard authority.commitWrite() else { return fail(.authorityRevoked) }
                plan.advance(step)
                postMouseUp(button: "left", point: end, clickState: 1, flagsRaw: flagsRaw)
                if !parsedMods.canonical.isEmpty { releaseModifiers(parsedMods.canonical) }
                steps += 1
            }
        }
    }

    private func executeCanvasPolylineDrag(
        points: [CGPoint],
        button: String,
        modifiers: [String],
        holdSpace: Bool,
        speed: CursorSpeedPreset,
        requireVerification: Bool,
        label: String,
        authority: LiveExecutionAuthority,
        verifyLive: () -> NativeInputError?,
        verifyPoint: (CGPoint) -> Bool,
        verifyReadback: (@MainActor () -> DragDropReadback)?
    ) async -> NativeInputOutcome {
        guard let start = points.first, let end = points.last, points.count >= 2, verifyPoint(start) else {
            return .refused(.invalidBounds("\(label) requires at least two points."))
        }
        guard let parsedMods = MacKeyMapper.parseModifiers(modifiers) else {
            return .refused(.unsupportedControl("Unsupported canvas modifier keys."))
        }
        let current = transport.currentCursorLocation() ?? start
        for pt in Self.interpolatePoints(from: current, to: start, speed: speed) where approachTarget {
            guard !Task.isCancelled, authority.isActive else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: released)
            }
            if let error = verifyLive() { return .refused(error) }
            transport.post(.mouseMoved(point: pt, tag: magicTag))
            if stepSleepMs > 0 { try? await Task.sleep(for: .milliseconds(stepSleepMs)) }
        }
        if let err = verifyLive() { return .refused(err) }
        guard !Task.isCancelled, authority.isActive, authority.commitWrite() else {
            return .refused(.authorityRevoked)
        }

        let flagsRaw = parsedMods.flags.rawValue
        let spaceCode: CGKeyCode = 49
        if holdSpace {
            tracker.keyDown(spaceCode)
            transport.post(.keyDown(keyCode: spaceCode, flagsRaw: flagsRaw, tag: magicTag))
        }
        guard pressModifiers(parsedMods.canonical, flags: parsedMods.flags, authority: authority) else {
            return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: settleHeldInputs())
        }

        guard !Task.isCancelled, authority.isActive else {
            return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: settleHeldInputs())
        }
        tracker.mouseDown(button)
        postMouseDown(button: button, point: start, clickState: 1, flagsRaw: flagsRaw)
        var steps = 1

        for pt in points.dropFirst() {
            guard !Task.isCancelled, authority.isActive, verifyPoint(pt) else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: steps, releasedInputs: released)
            }
            if let err = verifyLive() {
                let released = settleHeldInputs()
                return .interrupted(err, stepsExecuted: steps, releasedInputs: released)
            }
            guard authority.commitWrite() else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: steps, releasedInputs: released)
            }
            postMouseDragged(button: button, point: pt, flagsRaw: flagsRaw)
            steps += 1
            if stepSleepMs > 0 { try? await Task.sleep(for: .milliseconds(stepSleepMs)) }
        }

        guard !Task.isCancelled, authority.isActive, verifyPoint(end) else {
            let released = settleHeldInputs()
            return .interrupted(.authorityRevoked, stepsExecuted: steps, releasedInputs: released)
        }
        if let err = verifyLive() {
            let released = settleHeldInputs()
            return .interrupted(err, stepsExecuted: steps, releasedInputs: released)
        }

        guard authority.commitWrite() else {
            let released = settleHeldInputs()
            return .interrupted(.authorityRevoked, stepsExecuted: steps, releasedInputs: released)
        }
        postMouseUp(button: button, point: end, clickState: 1, flagsRaw: flagsRaw)
        if !parsedMods.canonical.isEmpty {
            releaseModifiers(parsedMods.canonical)
        }
        if holdSpace, tracker.keyUp(spaceCode) {
            transport.post(.keyUp(keyCode: spaceCode, flagsRaw: 0, tag: magicTag))
        }
        steps += 1

        let base = NativeInputOutcome.dispatched("\(label) sent across \(steps) steps", steps: steps)
        return finalizeCanvasOutcome(base, requireVerification: requireVerification, verifyReadback: verifyReadback)
    }

    // MARK: - Multi-Monitor Targeted Focus, Click, and Cross-Display Drag

    /// Focuses a strictly identified window on an explicitly resolved monitor, verifying
    /// display topology, Space constraints, and zero fallback to primary.
    public func focusOnDisplay(
        _ request: DisplayTargetedFocusRequest,
        displays: [WindowDisplay],
        authority: LiveExecutionAuthority,
        verifyTarget: @MainActor () -> InputTargetIdentity?,
        performFocus: @MainActor (InputTargetIdentity, WindowDisplay) -> Bool
    ) -> NativeInputOutcome {
        guard authority.mode == .drive else {
            return .refused(.requiresDriveMode("Display-targeted focus requires Drive mode."))
        }
        guard authority.isActive, !Task.isCancelled else {
            return .refused(.authorityRevoked)
        }
        let display: WindowDisplay
        switch MultiDisplayCoordinateResolver.resolveTargetDisplay(
            selector: request.selector,
            target: request.target,
            displays: displays,
            expectedTopologyRevision: request.expectedTopologyRevision,
            requiredSpaceID: request.requiredSpaceID
        ) {
        case .success(let d): display = d
        case .failure(let err): return .refused(err)
        }
        guard let live = verifyTarget() else {
            return .refused(.targetMismatch("Target window is unavailable on display \(display.id)."))
        }
        if let err = request.target.validateMatch(against: live) {
            return .refused(err)
        }
        guard authority.commitWrite() else { return .refused(.authorityRevoked) }
        guard performFocus(live, display) else {
            return .interrupted(.readbackMismatch("Failed to focus window \(live.windowID) on display \(display.id)."),
                                stepsExecuted: 1, releasedInputs: 0)
        }
        return .verifiedSuccess("Focused window \(live.windowID) on display \(display.id)")
    }

    /// Performs a display-targeted click (supporting AX, display-local, normalized, or image-pixel coordinates)
    /// across mixed-DPI/multi-monitor setups with strict topology and notch/bounds validation.
    public func clickOnDisplay(
        _ request: DisplayTargetedClickRequest,
        displaysProvider: @MainActor () -> [WindowDisplay],
        authority: LiveExecutionAuthority,
        verifyTarget: @MainActor () -> InputTargetIdentity?,
        verifyReadback: (@MainActor () -> DragDropReadback)? = nil
    ) async -> NativeInputOutcome {
        let initialDisplays = displaysProvider()
        let display: WindowDisplay
        switch MultiDisplayCoordinateResolver.resolveTargetDisplay(
            selector: request.selector,
            target: request.target,
            displays: initialDisplays,
            expectedTopologyRevision: request.expectedTopologyRevision,
            requiredSpaceID: request.requiredSpaceID
        ) {
        case .success(let d): display = d
        case .failure(let err): return .refused(err)
        }
        let point: CGPoint
        switch MultiDisplayCoordinateResolver.resolvePoint(request.coordinate, on: display, target: request.target) {
        case .success(let pt): point = pt
        case .failure(let err): return .refused(err)
        }
        let clickReq = MouseClickRequest(
            target: request.target,
            point: point,
            button: request.button,
            clickCount: request.clickCount,
            modifiers: request.modifiers,
            speed: request.speed,
            requireVerification: request.requireVerification
        )
        return await click(
            clickReq,
            authority: authority,
            verifyTarget: {
                let liveDisplays = displaysProvider()
                guard WindowDisplay.topologyRevision(for: liveDisplays) == request.expectedTopologyRevision else {
                    return nil
                }
                return verifyTarget()
            },
            verifyReadback: verifyReadback
        )
    }

    /// Performs a cross-display (and optionally cross-window / cross-application) drag across mixed-DPI monitors,
    /// checking topology revision and both display/window identities on every step.
    public func crossDisplayDrag(
        _ request: CrossDisplayDragRequest,
        displaysProvider: @escaping @MainActor () -> [WindowDisplay],
        authority: LiveExecutionAuthority,
        verifySourceTarget: @MainActor () -> InputTargetIdentity?,
        verifyDestinationTarget: @escaping @MainActor () -> InputTargetIdentity?,
        confirm: ((String) async -> Bool)? = nil,
        verifyUnobscured: (@MainActor (CGPoint, InputTargetIdentity) -> Bool)? = nil,
        verifyReadback: (@MainActor () async -> DragDropReadback)? = nil
    ) async -> NativeInputOutcome {
        let initialDisplays = displaysProvider()
        let srcDisplay: WindowDisplay
        switch MultiDisplayCoordinateResolver.resolveTargetDisplay(
            selector: request.sourceSelector,
            target: request.sourceTarget,
            displays: initialDisplays,
            expectedTopologyRevision: request.expectedTopologyRevision,
            requiredSpaceID: request.requiredSourceSpaceID
        ) {
        case .success(let d): srcDisplay = d
        case .failure(let err): return .refused(err)
        }
        let dstDisplay: WindowDisplay
        switch MultiDisplayCoordinateResolver.resolveTargetDisplay(
            selector: request.destinationSelector,
            target: request.destinationTarget,
            displays: initialDisplays,
            expectedTopologyRevision: request.expectedTopologyRevision,
            requiredSpaceID: request.requiredDestinationSpaceID
        ) {
        case .success(let d): dstDisplay = d
        case .failure(let err): return .refused(err)
        }
        let startAX: CGPoint
        switch MultiDisplayCoordinateResolver.resolvePoint(request.sourceCoordinate, on: srcDisplay, target: request.sourceTarget) {
        case .success(let pt): startAX = pt
        case .failure(let err): return .refused(err)
        }
        let endAX: CGPoint
        switch MultiDisplayCoordinateResolver.resolvePoint(request.destinationCoordinate, on: dstDisplay, target: request.destinationTarget) {
        case .success(let pt): endAX = pt
        case .failure(let err): return .refused(err)
        }
        let dragReq = DragAndDropRequest(
            sourceTarget: request.sourceTarget,
            destinationTarget: request.destinationTarget,
            startPoint: startAX,
            endPoint: endAX,
            modifiers: request.modifiers,
            speed: request.speed,
            allowCrossApplication: request.allowCrossApplication,
            requireVerification: request.requireVerification
        )
        return await dragAndDrop(
            dragReq,
            authority: authority,
            verifySourceTarget: {
                guard WindowDisplay.topologyRevision(for: displaysProvider()) == request.expectedTopologyRevision else {
                    return nil
                }
                return verifySourceTarget()
            },
            verifyDestinationTarget: {
                guard WindowDisplay.topologyRevision(for: displaysProvider()) == request.expectedTopologyRevision else {
                    return nil
                }
                return verifyDestinationTarget()
            },
            confirm: confirm,
            verifyUnobscured: verifyUnobscured,
            verifyReadback: verifyReadback
        )
    }

    /// Dispatches a bounded, target-bound key-chord shortcut in Drive mode with strict
    /// pre-event window/document validation and automatic held-key cleanup on abort.
    public func sendTargetChord(
        _ request: KeyChordRequest,
        authority: LiveExecutionAuthority? = nil,
        verifyTarget: @MainActor () -> InputTargetIdentity?
    ) async -> NativeInputOutcome {
        let spec: KeyStrokeSpec
        switch request.validate() {
        case .success(let parsed): spec = parsed
        case .failure(let err): return .refused(err)
        }
        if let authority {
            guard authority.mode == .drive else {
                return .refused(.requiresDriveMode("CGEvent key-chord dispatch requires Drive mode."))
            }
            guard authority.isActive else { return .refused(.authorityRevoked) }
        }
        var executed = 0
        for index in 0..<request.repeatCount {
            guard !Task.isCancelled, authority?.isActive != false else {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }
            guard let live = verifyTarget() else {
                let released = settleHeldInputs()
                return .interrupted(.targetMismatch("Bound target window unavailable for key chord."),
                                    stepsExecuted: executed, releasedInputs: released)
            }
            if let mismatch = request.target.validateMatch(against: live) {
                let released = settleHeldInputs()
                return .interrupted(mismatch, stepsExecuted: executed, releasedInputs: released)
            }
            if let authority, !authority.commitWrite() {
                let released = settleHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }

            tracker.keyDown(spec.keyCode)
            transport.post(.keyDown(keyCode: spec.keyCode, flagsRaw: spec.flags.rawValue, tag: magicTag))
            if tracker.keyUp(spec.keyCode) {
                transport.post(.keyUp(keyCode: spec.keyCode, flagsRaw: spec.flags.rawValue, tag: magicTag))
            }
            executed += 1
            if stepSleepMs > 0 && index + 1 < request.repeatCount {
                try? await Task.sleep(for: .milliseconds(stepSleepMs))
            }
        }
        return .dispatched("Drive key chord '\(request.chord)' dispatched \(executed)x", steps: executed)
    }

    /// Traverses a bounded menu hierarchy in Drive mode on a strictly verified target window.
    public func traverseMenuPath(
        _ request: MenuPathRequest,
        menuTree: BackgroundMenuNode,
        authority: LiveExecutionAuthority? = nil,
        verifyTarget: @MainActor () -> InputTargetIdentity?,
        invokeLeaf: @MainActor (BackgroundMenuNode) -> Bool
    ) async -> NativeInputOutcome {
        let validatedPath: [String]
        switch request.validate() {
        case .success(let p): validatedPath = p
        case .failure(let err): return .refused(err)
        }
        if let authority {
            guard authority.mode == .drive else {
                return .refused(.requiresDriveMode("Drive menu traversal requires Drive mode."))
            }
            guard authority.isActive else { return .refused(.authorityRevoked) }
        }
        guard let live = verifyTarget() else {
            return .refused(.targetMismatch("Bound target window is unavailable."))
        }
        if let mismatch = request.target.validateMatch(against: live) {
            return .refused(mismatch)
        }
        let leaf: BackgroundMenuNode
        switch BackgroundMenuNavigator.resolve(path: validatedPath, in: menuTree, requireEnabled: request.requireEnabled) {
        case .success(let node): leaf = node
        case .failure(let err): return .refused(err)
        }
        guard !Task.isCancelled, authority?.isActive != false else {
            return .refused(.authorityRevoked)
        }
        if let authority, !authority.commitWrite() {
            return .refused(.authorityRevoked)
        }
        guard invokeLeaf(leaf) else {
            return .interrupted(.readbackMismatch("Drive menu leaf invocation failed for '\(leaf.title)'."),
                                stepsExecuted: 1, releasedInputs: 0)
        }
        return .dispatched("Drive menu path '\(validatedPath.joined(separator: " -> "))' executed")
    }

    /// Releases every currently held key and mouse button immediately (called on Esc×2 stop).
    @discardableResult
    public func releaseAllHeldInputs() -> Int {
        let (keys, buttons) = tracker.drainAll()
        for code in keys {
            transport.post(.keyUp(keyCode: code, flagsRaw: 0, tag: magicTag))
        }
        let loc = transport.currentCursorLocation() ?? .zero
        for btn in buttons {
            transport.post(.mouseUp(button: btn, point: loc, clickState: 1, tag: magicTag))
        }
        releasedEarly += keys.count + buttons.count
        return keys.count + buttons.count
    }

    /// Releases what is left and returns everything released since the last outcome,
    /// including what Stop let go while the gesture was still waiting for its next step.
    private func settleHeldInputs() -> Int {
        releaseAllHeldInputs()
        defer { releasedEarly = 0 }
        return releasedEarly
    }

    /// Monotonic uptime milliseconds on the same `CLOCK_UPTIME_RAW` origin as `NSEvent`/`CGEvent`.
    nonisolated public static func monotonicUptimeMs() -> Double {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000.0
    }

    /// Validates an `NSEvent.timestamp` (uptime seconds) against the current monotonic uptime clock.
    /// Rejects non-finite, non-positive, or future timestamps by returning `nil` instead of
    /// mixing clocks or inventing a handler-entry timestamp.
    nonisolated public static func validatedEventInputMs(eventTimestampSeconds: TimeInterval, nowMs: Double) -> Double? {
        let candidateMs = eventTimestampSeconds * 1_000.0
        guard candidateMs.isFinite, candidateMs > 0, nowMs.isFinite, candidateMs <= nowMs else {
            return nil
        }
        return candidateMs
    }

    /// Installs global + local macOS Esc×2 kill-switch monitors using a monotonic uptime clock.
    public func installDoubleEscapeMonitor(windowSeconds: TimeInterval = 1.0, onTrigger: @escaping @MainActor () -> Void) {
        installDoubleEscapeMonitor(windowSeconds: windowSeconds) { _ in onTrigger() }
    }

    /// Installs global + local macOS Esc×2 kill-switch monitors and delivers the validated
    /// monotonic uptime input timestamp (ms) of the triggering second Escape key press,
    /// or `nil` when the event did not carry a valid monotonic timestamp.
    public func installDoubleEscapeMonitor(
        windowSeconds: TimeInterval = 1.0,
        onTriggerWithInputMs: @escaping @MainActor (Double?) -> Void
    ) {
        removeEscapeMonitors()
        let windowMs = max(0, windowSeconds * 1_000.0)
        let handler: @MainActor (NSEvent) -> Void = { [weak self] event in
            guard let self, event.keyCode == 53 else { return } // 53 = Escape
            let nowMs = Self.monotonicUptimeMs()
            let inputMs = Self.validatedEventInputMs(eventTimestampSeconds: event.timestamp, nowMs: nowMs)
            if self.lastEscTimeMs > 0 && nowMs >= self.lastEscTimeMs && (nowMs - self.lastEscTimeMs) <= windowMs {
                self.lastEscTimeMs = 0
                self.releaseAllHeldInputs()
                onTriggerWithInputMs(inputMs)
            } else {
                self.lastEscTimeMs = nowMs
            }
        }
        globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            Task { @MainActor in handler(event) }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            Task { @MainActor in handler(event) }
            return event
        }
    }

    public func removeEscapeMonitors() {
        if let g = globalKeyMonitor { NSEvent.removeMonitor(g); globalKeyMonitor = nil }
        if let l = localKeyMonitor { NSEvent.removeMonitor(l); localKeyMonitor = nil }
    }
}

private extension Double {
    func clamped(to range: ClosedRange<Double>) -> Double {
        min(range.upperBound, max(range.lowerBound, self))
    }
}
