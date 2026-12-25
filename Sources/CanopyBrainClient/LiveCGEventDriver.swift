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
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var lastEscTime: TimeInterval = 0
    private let transport: any NativeEventTransport
    public let magicTag: Int64
    private let stepSleepMs: UInt64

    public init(
        transport: (any NativeEventTransport)? = nil,
        magicTag: Int64 = defaultMagicTag,
        stepSleepMs: UInt64 = 16
    ) {
        self.transport = transport ?? LiveCGEventTransport()
        self.magicTag = magicTag
        self.stepSleepMs = stepSleepMs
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
            transport.post(.mouseUp(button: "left", point: target, clickState: Int64(clickIndex), tag: magicTag))
            tracker.mouseUp("left")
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
        transport.post(.keyUp(keyCode: spec.keyCode, flagsRaw: spec.flags.rawValue, tag: magicTag))
        tracker.keyUp(spec.keyCode)
        return true
    }

    /// Types Unicode text (supporting English, Hindi Devanagari, and symbols) via CGEvent.
    public func typeUnicode(_ text: String) {
        for scalar in text.utf16 {
            transport.post(.unicodeScalar(utf16: scalar, keyDown: true, tag: magicTag))
            transport.post(.unicodeScalar(utf16: scalar, keyDown: false, tag: magicTag))
        }
    }

    // MARK: - Bounded Target-Bound Drive Primitives

    /// Performs bounded, eased smooth scrolling anchored inside the verified target window.
    public func smoothScroll(
        _ request: SmoothScrollRequest,
        authority: LiveExecutionAuthority? = nil,
        verifyTarget: @MainActor () -> InputTargetIdentity?
    ) async -> NativeInputOutcome {
        if case .failure(let error) = request.validate() {
            return .refused(error)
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
            let released = releaseAllHeldInputs()
            return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: released)
        }
        guard !Task.isCancelled, authority?.isActive != false else {
            let released = releaseAllHeldInputs()
            return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: released)
        }
        var executed = 0

        for (stepIndex, delta) in deltas.enumerated() {
            guard !Task.isCancelled else {
                let released = releaseAllHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }
            if let authority, !authority.isActive {
                let released = releaseAllHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }
            guard let liveTarget = verifyTarget() else {
                let released = releaseAllHeldInputs()
                return .interrupted(.windowIdentityMismatch("Target window disappeared during smooth scroll."),
                                    stepsExecuted: executed, releasedInputs: released)
            }
            if let mismatch = request.target.validateMatch(against: liveTarget) {
                let released = releaseAllHeldInputs()
                return .interrupted(mismatch, stepsExecuted: executed, releasedInputs: released)
            }
            if let authority, !authority.commitWrite() {
                let released = releaseAllHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }

            let stepAnchor: CGPoint? = stepIndex == 0 ? anchor : nil
            transport.post(.scrollWheel(
                dx: Int32(delta.dx.rounded()),
                dy: Int32(delta.dy.rounded()),
                point: stepAnchor,
                tag: magicTag
            ))
            executed += 1
            if perStepDelayMs > 0 && stepIndex + 1 < deltas.count {
                try? await Task.sleep(for: .milliseconds(perStepDelayMs))
            }
        }
        return .verifiedSuccess("Drive smooth scroll dispatched \(executed) steps", steps: executed)
    }

    /// Performs bounded, target-bound drag-and-drop in Drive mode with per-step authority
    /// and window/document verification and guaranteed mouse-up cleanup on interruption.
    public func dragAndDrop(
        _ request: DragAndDropRequest,
        authority: LiveExecutionAuthority? = nil,
        verifySourceTarget: @MainActor () -> InputTargetIdentity?,
        verifyDestinationTarget: (@MainActor () -> InputTargetIdentity?)? = nil
    ) async -> NativeInputOutcome {
        if case .failure(let error) = request.validate() {
            return .refused(error)
        }
        if let authority {
            guard authority.mode == .drive else {
                return .refused(.requiresDriveMode("Pointer drag-and-drop requires Drive mode."))
            }
            guard authority.isActive else { return .refused(.authorityRevoked) }
        }
        func checkEndpoints() -> NativeInputError? {
            guard let src = verifySourceTarget() else {
                return .targetMismatch("Source window is unavailable.")
            }
            if let err = request.sourceTarget.validateMatch(against: src) { return err }
            let dst = (verifyDestinationTarget?() ?? src)
            if let err = request.destinationTarget.validateMatch(against: dst) { return err }
            return nil
        }

        if let err = checkEndpoints() { return .refused(err) }

        let currentCursor = transport.currentCursorLocation() ?? request.startPoint
        for pt in Self.interpolatePoints(from: currentCursor, to: request.startPoint, speed: request.speed) {
            guard !Task.isCancelled, authority?.isActive != false, checkEndpoints() == nil else {
                let released = releaseAllHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: 0, releasedInputs: released)
            }
            transport.post(.mouseMoved(point: pt, tag: magicTag))
            if stepSleepMs > 0 { try? await Task.sleep(for: .milliseconds(stepSleepMs)) }
        }

        if stepSleepMs > 0 {
            guard await request.speed.pauseBeforeAction() else {
                let released = releaseAllHeldInputs()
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

        tracker.mouseDown(request.button)
        transport.post(.mouseDown(button: request.button, point: request.startPoint, clickState: 1, tag: magicTag))
        var steps = 1

        if stepSleepMs > 0 && request.holdBeforeDragMs > 0 {
            try? await Task.sleep(for: .milliseconds(UInt64(request.holdBeforeDragMs)))
        }

        for pt in request.trajectoryPoints() {
            guard !Task.isCancelled, authority?.isActive != false else {
                let released = releaseAllHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: steps, releasedInputs: released)
            }
            if let err = checkEndpoints() {
                let released = releaseAllHeldInputs()
                return .interrupted(err, stepsExecuted: steps, releasedInputs: released)
            }
            transport.post(.mouseDragged(button: request.button, point: pt, tag: magicTag))
            steps += 1
            if stepSleepMs > 0 { try? await Task.sleep(for: .milliseconds(stepSleepMs)) }
        }

        if stepSleepMs > 0 && request.holdBeforeDropMs > 0 {
            try? await Task.sleep(for: .milliseconds(UInt64(request.holdBeforeDropMs)))
        }
        guard !Task.isCancelled, authority?.isActive != false else {
            let released = releaseAllHeldInputs()
            return .interrupted(.authorityRevoked, stepsExecuted: steps, releasedInputs: released)
        }
        if let err = checkEndpoints() {
            let released = releaseAllHeldInputs()
            return .interrupted(err, stepsExecuted: steps, releasedInputs: released)
        }

        transport.post(.mouseUp(button: request.button, point: request.endPoint, clickState: 1, tag: magicTag))
        tracker.mouseUp(request.button)
        steps += 1
        return .verifiedSuccess("Drive drag-and-drop completed across \(steps) steps", steps: steps)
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
                let released = releaseAllHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }
            guard let live = verifyTarget() else {
                let released = releaseAllHeldInputs()
                return .interrupted(.targetMismatch("Bound target window unavailable for key chord."),
                                    stepsExecuted: executed, releasedInputs: released)
            }
            if let mismatch = request.target.validateMatch(against: live) {
                let released = releaseAllHeldInputs()
                return .interrupted(mismatch, stepsExecuted: executed, releasedInputs: released)
            }
            if let authority, !authority.commitWrite() {
                let released = releaseAllHeldInputs()
                return .interrupted(.authorityRevoked, stepsExecuted: executed, releasedInputs: released)
            }

            tracker.keyDown(spec.keyCode)
            transport.post(.keyDown(keyCode: spec.keyCode, flagsRaw: spec.flags.rawValue, tag: magicTag))
            transport.post(.keyUp(keyCode: spec.keyCode, flagsRaw: spec.flags.rawValue, tag: magicTag))
            tracker.keyUp(spec.keyCode)
            executed += 1
            if stepSleepMs > 0 && index + 1 < request.repeatCount {
                try? await Task.sleep(for: .milliseconds(stepSleepMs))
            }
        }
        return .verifiedSuccess("Drive key chord '\(request.chord)' dispatched \(executed)x", steps: executed)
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
        return .verifiedSuccess("Drive menu path '\(validatedPath.joined(separator: " -> "))' executed")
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
        return keys.count + buttons.count
    }

    /// Installs global + local macOS Esc×2 kill-switch monitors.
    public func installDoubleEscapeMonitor(windowSeconds: TimeInterval = 1.0, onTrigger: @escaping @MainActor () -> Void) {
        removeEscapeMonitors()
        let handler: @MainActor (NSEvent) -> Void = { [weak self] event in
            guard let self, event.keyCode == 53 else { return } // 53 = Escape
            let now = Date().timeIntervalSince1970
            if now - self.lastEscTime <= windowSeconds {
                self.lastEscTime = 0
                self.releaseAllHeldInputs()
                onTrigger()
            } else {
                self.lastEscTime = now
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
