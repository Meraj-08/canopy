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

    public init(
        mouseDisplacementThresholdPx: Double = 24.0,
        injectionGraceWindowMs: UInt64 = 120,
        doubleEscapeWindowMs: UInt64 = 600,
        injectedEventMagicTag: Int64 = 0x4341_4E4F_5059 // "CANOPY"
    ) {
        self.mouseDisplacementThresholdPx = mouseDisplacementThresholdPx
        self.injectionGraceWindowMs = injectionGraceWindowMs
        self.doubleEscapeWindowMs = doubleEscapeWindowMs
        self.injectedEventMagicTag = injectedEventMagicTag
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
        var armed: Bool = false
        var lastCursorPoint: CGPoint?
        var lastSyntheticAtMs: UInt64 = 0
        var lastEscapeAtMs: UInt64 = 0
        var totalTakeovers: Int = 0
        var recentEvents: [TakeoverEvent] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State(config: HumanTakeoverConfig()))
    private let onTakeover: @Sendable (TakeoverEvent) -> Void

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?

    public init(
        config: HumanTakeoverConfig = HumanTakeoverConfig(),
        onTakeover: @escaping @Sendable (TakeoverEvent) -> Void
    ) {
        self.onTakeover = onTakeover
        lock.withLock { $0.config = config }
    }

    deinit {
        stopLiveMonitor()
    }

    /// Arms takeover detection (typically when Drive mode starts executing).
    public func arm(initialCursor: CGPoint? = nil) {
        lock.withLock { state in
            state.armed = true
            state.lastCursorPoint = initialCursor
            state.lastEscapeAtMs = 0
        }
    }

    /// Disarms takeover detection (when Canopy is idle or in Guide/Preview mode).
    public func disarm() {
        lock.withLock { state in
            state.armed = false
            state.lastCursorPoint = nil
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
            if let pt = targetPoint {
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
                state.lastSyntheticAtMs = nowMs
                return nil
            }
            guard state.armed else {
                state.lastCursorPoint = point
                return nil
            }
            if nowMs >= state.lastSyntheticAtMs &&
                (nowMs - state.lastSyntheticAtMs) <= state.config.injectionGraceWindowMs {
                state.lastCursorPoint = point
                return nil
            }
            defer { state.lastCursorPoint = point }
            guard let prev = state.lastCursorPoint else {
                return nil
            }
            let dx = Double(point.x - prev.x)
            let dy = Double(point.y - prev.y)
            let dist = hypot(dx, dy)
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
                return nil
            }
            guard state.armed else { return nil }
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
            guard state.armed else { return nil }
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

    /// Attaches a passive `.listenOnly` CGEventTap on macOS to stream real
    /// physical mouse & keyboard events into this detector.
    /// Returns `true` if the tap was installed (requires Accessibility permission).
    @discardableResult
    public func startLiveMonitor() -> Bool {
        guard eventTap == nil else { return true }
        let mask: CGEventMask =
            (1 << CGEventType.mouseMoved.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.keyDown.rawValue)

        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let detector = Unmanaged<HumanTakeoverDetector>.fromOpaque(refcon).takeUnretainedValue()
            let tag = event.getIntegerValueField(.eventSourceUserData)
            switch type {
            case .mouseMoved:
                detector.observeMouseMove(to: event.location, userDataTag: tag)
            case .leftMouseDown, .rightMouseDown:
                detector.observeMouseClick(at: event.location, userDataTag: tag)
            case .keyDown:
                let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
                detector.observeKeyDown(keyCode: keyCode, userDataTag: tag)
            default:
                break
            }
            return Unmanaged.passUnretained(event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: callback,
            userInfo: refcon
        ) else {
            return false
        }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.runLoopSource = source
        return true
    }

    /// Detaches the passive CGEventTap if running.
    public func stopLiveMonitor() {
        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            if let source = runLoopSource {
                CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            }
            CFMachPortInvalidate(tap)
        }
        eventTap = nil
        runLoopSource = nil
    }

    public static func monotonicMs() -> UInt64 {
        UInt64(DispatchTime.now().uptimeNanoseconds / 1_000_000)
    }
}
