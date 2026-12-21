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

    /// Time window (ms) after a Canopy-injected CGEvent during which matching
    /// cursor deltas are treated as synthetic rather than human.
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
        var pointerAnchor: CGPoint?
        var reviewWindow: Int64?
        var lastSyntheticAtMs: UInt64 = 0
        var lastEscapeAtMs: UInt64 = 0
        var totalTakeovers: Int = 0
        var recentEvents: [TakeoverEvent] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State(config: HumanTakeoverConfig()))
    private let onTakeover: @Sendable (TakeoverEvent) -> Void

    private let monitor = OSAllocatedUnfairLock<Monitor?>(initialState: nil)
    public func setReviewWindow(_ number: Int?) {
        lock.withLock { state in
            if state.reviewWindow != nil, number == nil {
                state.pointerAnchor = state.lastCursorPoint
            }
            state.reviewWindow = number.map(Int64.init)
        }
    }

    func setLessonWaiting(_ waiting: Bool) {
        lock.withLock {
            $0.lessonWaiting = waiting
            $0.pointerAnchor = $0.lastCursorPoint
        }
    }

    public var isMonitoring: Bool {
        monitor.withLock { $0 }?.healthy == true
    }

    public init(
        config: HumanTakeoverConfig = HumanTakeoverConfig(),
        onTakeover: @escaping @Sendable (TakeoverEvent) -> Void
    ) {
        self.onTakeover = onTakeover
        lock.withLock { $0.config = config }
    }

    /// Revoke on the input thread before scheduling any UI work.
    public convenience init(revoking authority: LiveExecutionAuthority,
                            config: HumanTakeoverConfig = HumanTakeoverConfig(),
                            onTakeover: @escaping @Sendable (TakeoverEvent) -> Void = { _ in }) {
        self.init(config: config) { [weak authority] event in
            authority?.revoke()
            onTakeover(event)
        }
    }

    deinit {
        stopLiveMonitor()
    }

    /// Arms takeover detection (typically when Drive mode starts executing).
    public func arm(initialCursor: CGPoint? = nil) {
        lock.withLock { state in
            state.armed = true
            state.lastCursorPoint = initialCursor
            state.pointerAnchor = initialCursor
            state.lastEscapeAtMs = 0
        }
    }

    /// Disarms takeover detection (when Canopy is idle or in Guide/Preview mode).
    public func disarm() {
        lock.withLock { state in
            state.armed = false
            state.lastCursorPoint = nil
            state.pointerAnchor = nil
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

    /// Records that Canopy itself is about to inject a synthetic mouse/keyboard
    /// event so the detector ignores the expected cursor move within the grace window.
    public func recordSyntheticInjection(targetPoint: CGPoint? = nil, nowMs: UInt64 = HumanTakeoverDetector.monotonicMs()) {
        lock.withLock { state in
            state.lastSyntheticAtMs = nowMs
            if state.config.pointerTolerance == .standard, let pt = targetPoint {
                state.lastCursorPoint = pt
            }
        }
    }

    /// Evaluates a mouse movement sample. Returns a `TakeoverEvent` if the move
    /// indicates physical human takeover while armed.
    @discardableResult
    public func observeMouseMove(
        to point: CGPoint,
        userDataTag: Int64 = 0,
        nowMs: UInt64 = HumanTakeoverDetector.monotonicMs()
    ) -> TakeoverEvent? {
        let triggered: TakeoverEvent? = lock.withLock { state in
            if userDataTag == state.config.injectedEventMagicTag {
                state.lastCursorPoint = point
                state.pointerAnchor = point
                state.lastSyntheticAtMs = nowMs
                return nil
            }
            guard state.armed, !state.lessonWaiting else {
                state.lastCursorPoint = point
                return nil
            }
            let assistive = state.config.pointerTolerance == .assistive
            // Assistive rebases only on observed tagged input, so an untagged
            // physical sample still counts immediately after a synthetic move.
            if !assistive, nowMs >= state.lastSyntheticAtMs &&
                (nowMs - state.lastSyntheticAtMs) <= state.config.injectionGraceWindowMs {
                state.lastCursorPoint = point
                return nil
            }
            defer { state.lastCursorPoint = point }
            guard let prev = state.lastCursorPoint else {
                state.pointerAnchor = point
                return nil
            }
            let dx = Double(point.x - prev.x)
            let dy = Double(point.y - prev.y)
            var dist = hypot(dx, dy)
            if assistive, state.reviewWindow == nil {
                // Small samples never advance the anchor. A series of them can
                // cross the bound, while a sudden move still uses the usual cutoff.
                let anchor = state.pointerAnchor ?? prev
                dist = max(dist, hypot(Double(point.x - anchor.x), Double(point.y - anchor.y)))
            }
            guard dist >= state.config.mouseDisplacementThresholdPx else {
                return nil
            }
            let event = TakeoverEvent(
                kind: .mouseDisplacement,
                timestampMs: nowMs,
                displacementPx: dist,
                detail: String(format: "Physical mouse moved %.1fpx during Drive mode", dist)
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
        let triggered: TakeoverEvent? = lock.withLock { state in
            if userDataTag == state.config.injectedEventMagicTag {
                state.lastSyntheticAtMs = nowMs
                state.lastCursorPoint = point
                state.pointerAnchor = point
                return nil
            }
            guard state.armed, !state.lessonWaiting else { return nil }
            let event = TakeoverEvent(
                kind: .mouseClick,
                timestampMs: nowMs,
                displacementPx: 0,
                detail: String(format: "Physical mouse click at (%.0f, %.0f)", point.x, point.y)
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

    /// Evaluates a key-down event (macOS virtual keycode; Escape = 53).
    /// Double-Escape always fires even if disarmed so it serves as a global kill switch.
    @discardableResult
    public func observeKeyDown(
        keyCode: UInt16,
        userDataTag: Int64 = 0,
        nowMs: UInt64 = HumanTakeoverDetector.monotonicMs()
    ) -> TakeoverEvent? {
        let triggered: TakeoverEvent? = lock.withLock { state in
            if userDataTag == state.config.injectedEventMagicTag {
                state.lastSyntheticAtMs = nowMs
                return nil
            }
            // Virtual keyCode 53 = Escape on macOS
            if keyCode == 53 {
                let delta = nowMs >= state.lastEscapeAtMs ? (nowMs - state.lastEscapeAtMs) : UInt64.max
                state.lastEscapeAtMs = nowMs
                if delta <= state.config.doubleEscapeWindowMs && delta > 0 {
                    let event = TakeoverEvent(
                        kind: .doubleEscape,
                        timestampMs: nowMs,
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
            guard state.armed, !state.lessonWaiting else { return nil }
            let event = TakeoverEvent(
                kind: .keyPress,
                timestampMs: nowMs,
                detail: "Physical keyboard input (keyCode=\(keyCode)) during Drive mode"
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

    private func receive(_ type: CGEventType, _ event: CGEvent) {
        let tag = event.getIntegerValueField(.eventSourceUserData)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            monitorFailed()
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            observeMouseMove(to: event.location, userDataTag: tag)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel:
            // A click in our nonactivating review panel is an approval UI
            // interaction. Do not disarm the tap while review is pending.
            let window = event.getIntegerValueField(.mouseEventWindowUnderMousePointer)
            if type == .leftMouseDown, window > 0, lock.withLock({ $0.reviewWindow == window }) { return }
            observeMouseClick(at: event.location, userDataTag: tag)
        case .keyDown:
            observeKeyDown(keyCode: UInt16(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode)),
                           userDataTag: tag)
        default:
            break
        }
    }

    private final class Monitor: @unchecked Sendable {
        weak var detector: HumanTakeoverDetector?
        let ready = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var stopped = false
        private var loop: CFRunLoop?
        private var port: CFMachPort?

        init(detector: HumanTakeoverDetector) { self.detector = detector }

        var healthy: Bool {
            lock.withLock {
                guard !stopped, let port else { return false }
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
                                        .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .keyDown]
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
                port = tap
                return true
            }) else { return }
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
