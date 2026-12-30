import CoreGraphics
import Foundation
import os

/// Snapshot of a physical user takeover event detected while Canopy is driving.
public struct TakeoverEvent: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case mouseDisplacement
        case mouseClick
        case keyPress
        case doubleEscape
        case monitorUnavailable
    }

    public let kind: Kind
    public let timestampMs: UInt64
    public let displacementPx: Double
    public let detail: String
    /// The user reached into the app Pip was working in from behind.
    package var inTargetApp = false

    public init(kind: Kind, timestampMs: UInt64, displacementPx: Double = 0, detail: String = "") {
        self.kind = kind
        self.timestampMs = timestampMs
        self.displacementPx = displacementPx
        self.detail = detail
    }
}

public enum PointerTolerance: String, Sendable {
    case standard
    case assistive

    public static let defaultsKey = "canopy.pointerTolerance"

    public init(storedValue: Any?) {
        self = (storedValue as? String).flatMap(Self.init(rawValue:)) ?? .standard
    }
}

/// Configuration for the macOS physical human takeover detector.
public struct HumanTakeoverConfig: Sendable, Equatable {
    /// Minimum physical cursor displacement (in logical points) that counts as
    /// intentional human mouse takeover during an active Drive step.
    public var mouseDisplacementThresholdPx: Double

    /// Retained for source compatibility. Tagged events never mask subsequent input.
    public var injectionGraceWindowMs: UInt64

    /// Maximum interval (ms) between two Escape key presses to trigger a hard
    /// emergency kill switch.
    public var doubleEscapeWindowMs: UInt64

    /// User-data magic tag stamped onto Canopy-injected CGEvents so the monitor
    /// ignores its own synthetic input deterministically.
    public var injectedEventMagicTag: Int64
    public var pointerTolerance: PointerTolerance

    public init(
        mouseDisplacementThresholdPx: Double = 24.0,
        injectionGraceWindowMs: UInt64 = 120,
        doubleEscapeWindowMs: UInt64 = 600,
        injectedEventMagicTag: Int64 = 0x4341_4E4F_5059, // "CANOPY"
        pointerTolerance: PointerTolerance = .standard
    ) {
        self.mouseDisplacementThresholdPx = mouseDisplacementThresholdPx
        self.injectionGraceWindowMs = injectionGraceWindowMs
        self.doubleEscapeWindowMs = doubleEscapeWindowMs
        self.injectedEventMagicTag = injectedEventMagicTag
        self.pointerTolerance = pointerTolerance
    }
}

/// Deterministic state machine + optional live macOS CGEventTap monitor that
/// detects when the human user physically grabs the mouse or keyboard during
/// Canopy Drive mode and immediately yields control.
///
/// The core state machine is pure and synchronously testable without needing
/// Accessibility permissions; calling `startLiveMonitor()` attaches a passive
/// `.listenOnly` CGEventTap on macOS when Accessibility is granted.
public final class HumanTakeoverDetector: @unchecked Sendable {
    private struct State {
        var config: HumanTakeoverConfig
        var lessonWaiting = false
        var armed: Bool = false
        var lastCursorPoint: CGPoint?
        // Net displacement since rest, excluding tagged cursor repositioning.
        var movement = CGVector.zero
        var lastMovementMs: UInt64?

        mutating func resetMotion() {
            movement = .zero
            lastMovementMs = nil
        }

        mutating func displacement(dx: Double, dy: Double, nowMs: UInt64) -> Double {
            // Very slow or stop-start samples 750 ms apart do not accumulate.
            if let lastMovementMs, nowMs >= lastMovementMs, nowMs - lastMovementMs >= 750 {
                resetMotion()
            }
            if dx != 0 || dy != 0 { lastMovementMs = max(lastMovementMs ?? 0, nowMs) }
            movement.dx += dx
            movement.dy += dy
            return hypot(movement.dx, movement.dy)
        }

        var composer: Composer?
        var scope = TakeoverScope.everything
        var lastInputMs: UInt64?
        // A press that began outside the target. It can only touch it by being dropped there.
        var pressElsewhere = false

        weak var authority: LiveExecutionAuthority?
        var reviewWindow: Int64?
        var reviewID: UUID?
        var overlayIDs = Set<UInt32>()
        var settling: UUID?
        var settlingStart: UInt64 = 0
        var settlingDeadline: ContinuousClock.Instant?
        var reviewMovement: UInt64?
        var reviewing: Bool { reviewID != nil }
        var observesInput: Bool { armed && (!lessonWaiting || reviewing) }

        mutating func closeReview() {
            reviewWindow = nil
            reviewID = nil
            overlayIDs.removeAll()
            settling = nil
            settlingDeadline = nil
            reviewMovement = nil
            resetMotion()
            authority?.setReviewWaiting(false)
        }

        var lastEscapeAtMs: UInt64 = 0
        var totalTakeovers: Int = 0
        var recentEvents: [TakeoverEvent] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State(config: HumanTakeoverConfig()))
    private let onTakeover: @Sendable (TakeoverEvent) -> Void
    private let probe: TouchProbe

    private let monitor = OSAllocatedUnfairLock<Monitor?>(initialState: nil)
    package var reviewPending: Bool { lock.withLock { $0.reviewing } }

    public func setReviewWindow(_ number: Int?) {
        if let number, number > 0 {
            _ = openReview(window: number, overlay: nil)
        } else {
            lock.withLock { if $0.reviewing { $0.closeReview() } }
        }
    }

    package func openReview(window: Int?, overlay: UInt32?, outline: UInt32? = nil) -> UUID {
        lock.withLock { state in
            let id = UUID()
            state.authority?.setReviewWaiting(true)
            state.composer = nil
            state.reviewID = id
            state.reviewWindow = window.flatMap { $0 > 0 ? Int64($0) : nil }
            state.overlayIDs = Set([overlay, outline].compactMap { $0 }.filter { $0 > 0 })
            state.settling = nil
            state.reviewMovement = nil
            state.resetMotion()
            return id
        }
    }

    package func cancelReview(_ id: UUID) {
        lock.withLock { if $0.reviewID == id { $0.closeReview() } }
    }

    // Called synchronously on Allow. No further clicks or scrolls are exempt.
    package func beginSettling(for id: UUID, nowMs: UInt64 = HumanTakeoverDetector.monotonicMs()) -> Bool {
        lock.withLock { state in
            guard state.armed, state.reviewID == id, state.reviewWindow != nil else { return false }
            state.settling = id
            state.settlingStart = nowMs
            state.settlingDeadline = .now + .seconds(5)
            // Rest on the button before Allow cannot cover the hand leaving it.
            state.reviewMovement = nowMs
            state.reviewWindow = nil
            return true
        }
    }

    enum Settlement: Equatable { case waiting, ready, stopped }

    func settlement(_ id: UUID, nowMs: UInt64) -> Settlement {
        let (result, timeout): (Settlement, TakeoverEvent?) = lock.withLock { state in
            guard state.armed, state.settling == id, state.authority?.isRevoked != true else {
                return (.stopped, nil)
            }
            // Never infer approval from a missed timer. ContinuousClock also
            // counts time asleep, unlike the input event uptime clock.
            guard let deadline = state.settlingDeadline, .now < deadline,
                  nowMs >= state.settlingStart, nowMs - state.settlingStart < 5000 else {
                state.armed = false
                let event = TakeoverEvent(kind: .mouseDisplacement, timestampMs: nowMs,
                                          detail: "The wait after approval timed out.")
                state.totalTakeovers += 1
                state.recentEvents.append(event)
                if state.recentEvents.count > 50 { state.recentEvents.removeFirst() }
                return (.stopped, event)
            }
            guard let last = state.reviewMovement, nowMs >= last, nowMs - last >= 300 else {
                return (.waiting, nil)
            }
            state.closeReview()
            return (.ready, nil)
        }
        if let timeout { onTakeover(timeout) }
        return result
    }

    // Keep the gate closed until the actor delivering the decision can run.
    @MainActor package func waitForRest(_ id: UUID, deadline: ContinuousClock.Instant) async -> Bool {
        let authority = lock.withLock { $0.authority }
        while !Task.isCancelled && .now < deadline && authority?.isActive != false {
            switch settlement(id, nowMs: Self.monotonicMs()) {
            case .ready: return !Task.isCancelled && .now < deadline && authority?.isActive != false
            case .stopped: return false
            case .waiting: try? await Task.sleep(for: .milliseconds(15))
            }
        }
        return false
    }

    func setLessonWaiting(_ waiting: Bool) {
        lock.withLock {
            $0.lessonWaiting = waiting
            $0.resetMotion()
        }
    }

    public var isMonitoring: Bool {
        monitor.withLock { $0 }?.healthy == true
    }

    public convenience init(
        config: HumanTakeoverConfig = HumanTakeoverConfig(),
        onTakeover: @escaping @Sendable (TakeoverEvent) -> Void
    ) {
        self.init(config: config, probe: .live, onTakeover: onTakeover)
    }

    init(config: HumanTakeoverConfig = HumanTakeoverConfig(), probe: TouchProbe,
         onTakeover: @escaping @Sendable (TakeoverEvent) -> Void) {
        self.onTakeover = onTakeover
        self.probe = probe
        lock.withLock { $0.config = config }
    }

    /// Revoke on the input thread before scheduling any UI work.
    public convenience init(revoking authority: LiveExecutionAuthority,
                            config: HumanTakeoverConfig = HumanTakeoverConfig(),
                            onTakeover: @escaping @Sendable (TakeoverEvent) -> Void = { _ in }) {
        self.init(revoking: authority, config: config, probe: .live, onTakeover: onTakeover)
    }

    convenience init(revoking authority: LiveExecutionAuthority, config: HumanTakeoverConfig = HumanTakeoverConfig(),
                     probe: TouchProbe, onTakeover: @escaping @Sendable (TakeoverEvent) -> Void = { _ in }) {
        self.init(config: config, probe: probe) { [weak authority] event in
            authority?.revoke()
            onTakeover(event)
        }
        lock.withLock { $0.authority = authority }
    }

    deinit {
        stopLiveMonitor()
    }

    /// Arms takeover detection (typically when Drive mode starts executing).
    public func arm(initialCursor: CGPoint? = nil) {
        lock.withLock { state in
            state.composer = nil
            state.armed = true
            state.lastCursorPoint = initialCursor
            state.resetMotion()
            state.lastEscapeAtMs = 0
            state.scope = .everything
            state.lastInputMs = nil
            state.pressElsewhere = false
        }
    }

    package var scope: TakeoverScope { lock.withLock { $0.scope } }

    /// Set after a window is bound. Input elsewhere no longer ends Pip's turn.
    package func watch(_ scope: TakeoverScope) {
        lock.withLock {
            guard $0.scope != scope else { return }
            $0.composer = nil
            $0.scope = scope
            $0.pressElsewhere = false
            $0.resetMotion()
        }
    }

    /// A step needs the app in front. Hand the keyboard over only during a pause
    /// in the user's own input (and not while a mouse button is held elsewhere).
    /// From here on any input takes over again.
    package func claimInput(quietMs: UInt64, nowMs: UInt64 = HumanTakeoverDetector.monotonicMs()) -> Bool {
        lock.withLock { state in
            guard state.armed, !state.reviewing, !state.pressElsewhere else { return false }
            if let last = state.lastInputMs, nowMs < last || nowMs - last < quietMs { return false }
            state.scope = .everything
            state.pressElsewhere = false
            state.resetMotion()
            return true
        }
    }

    /// The scope this input was judged harmless under. The probe can take
    /// milliseconds, so the caller must still find that same scope afterwards.
    private func harmless(tag: Int64, reaches: (Set<pid_t>) -> Bool) -> TakeoverScope? {
        let scope = lock.withLock { state in
            state.observesInput && tag != state.config.injectedEventMagicTag ? state.scope : .everything
        }
        switch scope {
        case .everything: return nil
        case .nothing: return scope
        case .app(let pid): return reaches([pid]) ? nil : scope
        case .apps(let pids): return reaches(pids) ? nil : scope
        }
    }

    /// Disarms takeover detection (when Canopy is idle or in Guide/Preview mode).
    public func disarm() {
        lock.withLock { state in
            state.composer = nil
            state.armed = false
            state.lastCursorPoint = nil
            state.resetMotion()
            state.reviewWindow = nil
        }
    }

    public var isArmed: Bool {
        lock.withLock { $0.armed }
    }

    public var takeoverCount: Int {
        lock.withLock { $0.totalTakeovers }
    }

    public var recentTakeoverEvents: [TakeoverEvent] {
        lock.withLock { $0.recentEvents }
    }

    /// An intended injection may never be posted. Only observed tags count.
    @available(*, deprecated, message: "Tag injected events instead")
    public func recordSyntheticInjection(targetPoint: CGPoint? = nil, nowMs: UInt64 = HumanTakeoverDetector.monotonicMs()) {}

    /// Evaluates a mouse movement sample. Returns a `TakeoverEvent` if the move
    /// indicates physical human takeover while armed.
    @discardableResult
    public func observeMouseMove(
        to point: CGPoint,
        userDataTag: Int64 = 0,
        nowMs: UInt64 = HumanTakeoverDetector.monotonicMs()
    ) -> TakeoverEvent? {
        observeMotion(to: point, userDataTag: userDataTag, eventMs: nowMs, deliveredMs: nowMs)
    }

    @discardableResult
    private func observeMotion(to point: CGPoint, userDataTag: Int64, eventMs: UInt64,
                               deliveredMs: UInt64) -> TakeoverEvent? {
        let spared = lock.withLock { state in
            state.observesInput && userDataTag != state.config.injectedEventMagicTag && state.scope != .everything
                ? state.scope : nil
        }
        let triggered: TakeoverEvent? = lock.withLock { state in
            defer { state.lastCursorPoint = point }
            guard state.observesInput, userDataTag != state.config.injectedEventMagicTag else { return nil }
            state.lastInputMs = max(state.lastInputMs ?? 0, deliveredMs)
            if state.reviewing {
                state.reviewMovement = max(state.reviewMovement ?? 0, deliveredMs)
                return nil
            }
            if let spared, state.scope == spared { return nil }
            guard let previous = state.lastCursorPoint else { return nil }
            let dx = Double(point.x - previous.x)
            let dy = Double(point.y - previous.y)
            let step = hypot(dx, dy)
            let travel = state.displacement(dx: dx, dy: dy, nowMs: eventMs)
            let cutoff = state.config.mouseDisplacementThresholdPx
            let drift = state.config.pointerTolerance == .assistive ? cutoff : cutoff / 2
            guard step >= cutoff || travel >= drift else { return nil }
            let dist = max(step, travel)
            let event = TakeoverEvent(
                kind: .mouseDisplacement,
                timestampMs: eventMs,
                displacementPx: dist,
                detail: String(format: "Physical mouse moved %.1fpx while Pip was working", dist)
            )
            state.armed = false
            state.totalTakeovers += 1
            state.recentEvents.append(event)
            if state.recentEvents.count > 50 {
                state.recentEvents.removeFirst(state.recentEvents.count - 50)
            }
            return event
        }

        if let triggered {
            onTakeover(triggered)
        }
        return triggered
    }

    /// Evaluates a physical mouse click. Any non-synthetic click while armed
    /// immediately yields control to the user.
    @discardableResult
    public func observeMouseClick(
        at point: CGPoint,
        userDataTag: Int64 = 0,
        nowMs: UInt64 = HumanTakeoverDetector.monotonicMs()
    ) -> TakeoverEvent? {
        observePointerAction(at: point, reviewTarget: nil, userDataTag: userDataTag,
                             eventMs: nowMs, deliveredMs: nowMs)
    }

    private func observePointerAction(at point: CGPoint, reviewTarget: Int64?,
                                      pressed: Bool = false, userDataTag: Int64,
                                      eventMs: UInt64, deliveredMs: UInt64) -> TakeoverEvent? {
        let spared = harmless(tag: userDataTag) { probe.pointer(at: point, reachesAny: $0) }
        let triggered: TakeoverEvent? = lock.withLock { state in
            if userDataTag == state.config.injectedEventMagicTag {
                state.lastCursorPoint = point
                return nil
            }
            // Keep delivery time for all quiet-window / decision state; carry event time only in TakeoverEvent.
            state.lastInputMs = max(state.lastInputMs ?? 0, deliveredMs)
            guard state.observesInput else { return nil }
            if let reviewTarget, state.reviewWindow == reviewTarget {
                state.lastCursorPoint = point
                return nil
            }
            if let spared, state.scope == spared {
                if pressed { state.pressElsewhere = true }
                state.lastCursorPoint = point
                return nil
            }
            var event = TakeoverEvent(
                kind: .mouseClick,
                timestampMs: eventMs,
                displacementPx: 0,
                detail: String(format: "Physical mouse click at (%.0f, %.0f)", point.x, point.y)
            )
            event.inTargetApp = state.scope != .everything
            state.armed = false
            state.totalTakeovers += 1
            state.recentEvents.append(event)
            if state.recentEvents.count > 50 {
                state.recentEvents.removeFirst(state.recentEvents.count - 50)
            }
            return event
        }
        if let triggered {
            onTakeover(triggered)
        }
        return triggered
    }

    package enum ComposerOwner: Equatable {
        case motion(UUID)
        case draft(UUID)
    }

    private struct Composer {
        let owner: ComposerOwner
        let openedMs = HumanTakeoverDetector.monotonicMs()
        let deadline: ContinuousClock.Instant
        var edited = false
    }

    /// Only while the old writer is retired and the HUD request field has focus.
    package func beginComposer(_ owner: ComposerOwner, until deadline: ContinuousClock.Instant) {
        lock.withLock { state in
            guard state.armed, state.scope == .everything, !state.reviewing,
                  state.composer == nil, ContinuousClock.now < deadline else { return }
            state.composer = Composer(owner: owner, deadline: deadline)
        }
    }

    package func editedComposer(_ owner: ComposerOwner) -> Bool {
        lock.withLock { state in
            guard let composer = state.composer, composer.owner == owner else { return false }
            return state.armed && composer.edited && ContinuousClock.now < composer.deadline
        }
    }

    @discardableResult
    package func endComposer(_ owner: ComposerOwner) -> Bool {
        lock.withLock { state in
            guard let composer = state.composer, composer.owner == owner else { return false }
            state.composer = nil
            return state.armed && composer.edited && ContinuousClock.now < composer.deadline
        }
    }

    /// Physical letter keys, space, deletion, Return and Command-V. No app shortcuts.
    private static func composerKey(_ code: UInt16, flags: CGEventFlags) -> Bool {
        guard flags.isDisjoint(with: [.maskControl, .maskAlternate, .maskSecondaryFn]) else { return false }
        if flags.contains(.maskCommand) { return code == 9 && !flags.contains(.maskShift) }
        switch code {
        case 0...9, 11...17, 31, 32, 34, 35, 37, 38, 40, 45, 46, 49, 51: return true
        default: return false
        }
    }

    /// Evaluates a key-down event (macOS virtual keycode; Escape = 53).
    /// Double-Escape always fires even if disarmed so it serves as a global kill switch.
    @discardableResult
    public func observeKeyDown(
        keyCode: UInt16,
        flags: CGEventFlags = [],
        userDataTag: Int64 = 0,
        nowMs: UInt64 = HumanTakeoverDetector.monotonicMs()
    ) -> TakeoverEvent? {
        observeKeyDown(keyCode: keyCode, flags: flags, userDataTag: userDataTag,
                       eventMs: nowMs, deliveredMs: nowMs)
    }

    @discardableResult
    private func observeKeyDown(
        keyCode: UInt16,
        flags: CGEventFlags,
        userDataTag: Int64,
        eventMs: UInt64,
        deliveredMs: UInt64,
        destination: Int64 = 0
    ) -> TakeoverEvent? {
        let spared = harmless(tag: userDataTag) { probe.key(keyCode, flags: flags, reachesAny: $0) }
        let triggered: TakeoverEvent? = lock.withLock { state in
            if userDataTag == state.config.injectedEventMagicTag {
                return nil
            }
            // Keep delivery time for all quiet-window and Esc×2 decisions; carry event time only in TakeoverEvent.
            state.lastInputMs = max(state.lastInputMs ?? 0, deliveredMs)
            // Virtual keyCode 53 = Escape on macOS
            if keyCode == 53 {
                let delta = deliveredMs >= state.lastEscapeAtMs ? (deliveredMs - state.lastEscapeAtMs) : UInt64.max
                state.lastEscapeAtMs = deliveredMs
                if delta <= state.config.doubleEscapeWindowMs && delta > 0 {
                    let event = TakeoverEvent(
                        kind: .doubleEscape,
                        timestampMs: eventMs,
                        detail: "Global Esc×2 kill switch pressed"
                    )
                    state.armed = false
                    state.totalTakeovers += 1
                    state.recentEvents.append(event)
                    if state.recentEvents.count > 50 {
                        state.recentEvents.removeFirst(state.recentEvents.count - 50)
                    }
                    return event
                }
            }
            guard state.observesInput else { return nil }
            if let spared, state.scope == spared { return nil }
            if let composer = state.composer, eventMs >= composer.openedMs, ContinuousClock.now < composer.deadline,
               state.scope == .everything, !state.reviewing, destination == Int64(getpid()) {
                if Self.composerKey(keyCode, flags: flags) {
                    state.composer?.edited = true
                    return nil
                }
                if keyCode == 36, composer.edited,
                   flags.isDisjoint(with: [.maskCommand, .maskAlternate, .maskControl, .maskShift]) { return nil }
            }
            var event = TakeoverEvent(
                kind: .keyPress,
                timestampMs: eventMs,
                detail: "Physical keyboard input (keyCode=\(keyCode)) while Pip was working"
            )
            event.inTargetApp = state.scope != .everything
            state.armed = false
            state.totalTakeovers += 1
            state.recentEvents.append(event)
            if state.recentEvents.count > 50 {
                state.recentEvents.removeFirst(state.recentEvents.count - 50)
            }
            return event
        }
        if let triggered {
            onTakeover(triggered)
        }
        return triggered
    }

    /// Install before connecting. An AX scan can block the main run loop for
    /// seconds, so the tap and its refcon live on a dedicated thread.
    public func startLiveMonitor() -> Bool {
        guard CGPreflightListenEventAccess() else { return false }
        let tap = Monitor(detector: self)
        guard monitor.withLock({ current in
            guard current == nil else { return false }
            current = tap
            return true
        }) else { return isMonitoring }
        Thread.detachNewThread { tap.run() }
        guard tap.ready.wait(timeout: .now() + 1) == .success, tap.healthy else {
            stopLiveMonitor()
            return false
        }
        return true
    }

    public func stopLiveMonitor() {
        let tap = monitor.withLock { current in
            defer { current = nil }
            return current
        }
        tap?.stop()
    }

    private func monitorFailed() {
        disarm()
        onTakeover(.init(kind: .monitorUnavailable, timestampMs: Self.monotonicMs()))
    }

    // Scroll events may lack the mouse window field. Use Quartz coordinates
    // throughout, including on displays above or to the left of the main one.
    static func frontWindow(at point: CGPoint, rows: [[String: Any]], overlays: Set<UInt32> = []) -> Int64? {
        for row in rows {
            if let number = row[kCGWindowNumber as String] as? NSNumber, overlays.contains(number.uint32Value) { continue }
            guard let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return nil }
            guard rect.contains(point) else { continue }
            return (row[kCGWindowNumber as String] as? NSNumber)?.int64Value
        }
        return nil
    }

    private func windowAt(_ point: CGPoint) -> Int64? {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                     kCGNullWindowID) as? [[String: Any]] else { return nil }
        return Self.frontWindow(at: point, rows: rows, overlays: lock.withLock { $0.overlayIDs })
    }

    static func eventUptimeMs(_ event: CGEvent, deliveredMs: UInt64) -> UInt64 {
        let stamp = event.timestamp / 1_000_000
        return (stamp > 0 && stamp <= deliveredMs) ? stamp : deliveredMs
    }

    func receive(_ type: CGEventType, _ event: CGEvent,
                 deliveredMs: UInt64 = HumanTakeoverDetector.monotonicMs(), hitTest: ((CGPoint) -> Int64?)? = nil) {
        let tag = event.getIntegerValueField(.eventSourceUserData)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            monitorFailed()
        case .mouseMoved:
            // Measure gaps in the input stream, not scheduler gaps. During
            // approval, count rest only from delivery of the latest motion.
            observeMotion(to: event.location, userDataTag: tag,
                          eventMs: Self.eventUptimeMs(event, deliveredMs: deliveredMs),
                          deliveredMs: deliveredMs)
        case .leftMouseUp, .rightMouseUp, .otherMouseUp:
            // Releasing a drag over the target can drop something into it.
            let dropped = lock.withLock { state in
                guard tag != state.config.injectedEventMagicTag, state.scope != .everything else { return false }
                defer { state.pressElsewhere = false }
                return state.pressElsewhere
            }
            if dropped {
                _ = observePointerAction(at: event.location, reviewTarget: nil, userDataTag: tag,
                                         eventMs: Self.eventUptimeMs(event, deliveredMs: deliveredMs),
                                         deliveredMs: deliveredMs)
            }
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel,
             .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let pressed = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type)
            let coasting = type == .scrollWheel && event.getIntegerValueField(.scrollWheelEventMomentumPhase) != 0
            let location = event.location
            let elsewhere = lock.withLock { state in
                guard tag != state.config.injectedEventMagicTag, state.scope != .everything, !pressed,
                      coasting || (type != .scrollWheel && state.pressElsewhere) else { return false }
                // Still going to the window where it started.
                state.lastInputMs = max(state.lastInputMs ?? 0, deliveredMs)
                state.lastCursorPoint = location
                return true
            }
            guard !elsewhere else { return }
            let panelInteraction = type == .leftMouseDown || type == .scrollWheel || type == .leftMouseDragged
            var target: Int64?
            if panelInteraction, lock.withLock({ $0.reviewWindow != nil && tag != $0.config.injectedEventMagicTag }) {
                let window = event.getIntegerValueField(.mouseEventWindowUnderMousePointer)
                target = window > 0 ? window : (hitTest ?? windowAt)(event.location)
            }
            _ = observePointerAction(at: event.location, reviewTarget: target, pressed: pressed, userDataTag: tag,
                                     eventMs: Self.eventUptimeMs(event, deliveredMs: deliveredMs),
                                     deliveredMs: deliveredMs)
        case .keyDown:
            observeKeyDown(keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
                           flags: event.flags, userDataTag: tag,
                           eventMs: Self.eventUptimeMs(event, deliveredMs: deliveredMs),
                           deliveredMs: deliveredMs,
                           destination: event.getIntegerValueField(.eventTargetUnixProcessID))
        default:
            break
        }
    }

    // An enabled tap can still have a stalled run loop. A stale heartbeat
    // fails the same health check used before each native write.
    struct Heartbeat {
        var last: ContinuousClock.Instant
        func fresh(at now: ContinuousClock.Instant) -> Bool {
            now >= last && now - last < .milliseconds(300)
        }
    }

    private final class Monitor: @unchecked Sendable {
        weak var detector: HumanTakeoverDetector?
        let ready = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var stopped = false
        private var heartbeat: Heartbeat?
        private var loop: CFRunLoop?
        private var port: CFMachPort?

        init(detector: HumanTakeoverDetector) { self.detector = detector }

        var healthy: Bool {
            lock.withLock {
                guard !stopped, let port, heartbeat?.fresh(at: .now) == true else { return false }
                return CFMachPortIsValid(port) && CGEvent.tapIsEnabled(tap: port)
            }
        }

        func stop() {
            lock.withLock {
                stopped = true
                if let loop {
                    CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) {
                        CFRunLoopStop(CFRunLoopGetCurrent())
                    }
                    CFRunLoopWakeUp(loop)
                }
            }
        }

        func run() {
            let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                        .leftMouseDown, .rightMouseDown, .otherMouseDown,
                                        .leftMouseUp, .rightMouseUp, .otherMouseUp, .scrollWheel, .keyDown]
            let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
            let callback: CGEventTapCallBack = { _, type, event, context in
                if let context {
                    let monitor = Unmanaged<Monitor>.fromOpaque(context).takeUnretainedValue()
                    monitor.detector?.receive(type, event)
                }
                return Unmanaged.passUnretained(event)
            }
            guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                    options: .listenOnly, eventsOfInterest: mask, callback: callback,
                    userInfo: Unmanaged.passUnretained(self).toOpaque()),
                  let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0),
                  let current = CFRunLoopGetCurrent() else {
                ready.signal()
                return
            }
            defer { CFMachPortInvalidate(tap) }
            CFRunLoopAddSource(current, source, .defaultMode)
            CGEvent.tapEnable(tap: tap, enable: true)
            guard lock.withLock({
                guard !stopped else { return false }
                loop = current
                heartbeat = Heartbeat(last: .now)
                port = tap
                return true
            }) else { return }
            let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
                guard let self else { return }
                let stalled = self.lock.withLock {
                    guard !self.stopped else { return false }
                    let now = ContinuousClock.now
                    guard self.heartbeat?.fresh(at: now) == true else { return true }
                    self.heartbeat = Heartbeat(last: now)
                    return false
                }
                if stalled {
                    self.detector?.monitorFailed()
                    self.stop()
                }
            }
            RunLoop.current.add(timer, forMode: .default)
            defer { timer.invalidate() }
            CFRunLoopPerformBlock(current, CFRunLoopMode.defaultMode.rawValue) { self.ready.signal() }
            CFRunLoopRun()
            let failed = lock.withLock {
                port = nil
                loop = nil
                return !stopped
            }
            if failed { detector?.monitorFailed() }
        }
    }

    public static func monotonicMs() -> UInt64 {
        UInt64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }
}
