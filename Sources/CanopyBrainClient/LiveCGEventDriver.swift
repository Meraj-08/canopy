import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Live macOS CoreGraphics input driver with smooth cursor interpolation, chord dispatch,
/// guaranteed emergency release of held inputs, and global Esc×2 kill-switch monitoring.
@MainActor
public final class LiveCGEventDriver {
    private var tracker = HeldInputTracker()
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?
    private var lastEscTime: TimeInterval = 0

    public init() {}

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
    public func clickNormalized(nx: Double, ny: Double, doubleClick: Bool = false, speed: CursorSpeedPreset = .normal) async {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let target = CGPoint(
            x: screen.frame.minX + nx.clamped(to: 0.0...1.0) * screen.frame.width,
            y: screen.frame.minY + ny.clamped(to: 0.0...1.0) * screen.frame.height
        )
        let current = CGEvent(source: nil)?.location ?? target
        for pt in Self.interpolatePoints(from: current, to: target, speed: speed) {
            if let move = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: pt, mouseButton: .left) {
                move.post(tap: .cghidEventTap)
            }
            try? await Task.sleep(for: .milliseconds(16))
        }

        let clicks = doubleClick ? 2 : 1
        for clickIndex in 1...clicks {
            tracker.mouseDown("left")
            if let down = CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: target, mouseButton: .left) {
                down.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: target, mouseButton: .left) {
                up.setIntegerValueField(.mouseEventClickState, value: Int64(clickIndex))
                up.post(tap: .cghidEventTap)
            }
            tracker.mouseUp("left")
            if doubleClick && clickIndex == 1 {
                try? await Task.sleep(for: .milliseconds(45))
            }
        }
    }

    /// Dispatches a key chord string (e.g. `"cmd+k"`, `"return"`) via CGEvent.
    public func sendChord(_ chord: String) -> Bool {
        guard let spec = MacKeyMapper.parseChord(chord) else { return false }
        tracker.keyDown(spec.keyCode)
        if let down = CGEvent(keyboardEventSource: nil, virtualKey: spec.keyCode, keyDown: true) {
            down.flags = spec.flags
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(keyboardEventSource: nil, virtualKey: spec.keyCode, keyDown: false) {
            up.flags = spec.flags
            up.post(tap: .cghidEventTap)
        }
        tracker.keyUp(spec.keyCode)
        return true
    }

    /// Types Unicode text (supporting English, Hindi Devanagari, and symbols) via CGEvent.
    public func typeUnicode(_ text: String) {
        for scalar in text.utf16 {
            var unit = scalar
            if let down = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true) {
                down.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
                down.post(tap: .cghidEventTap)
            }
            if let up = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: false) {
                up.keyboardSetUnicodeString(stringLength: 1, unicodeString: &unit)
                up.post(tap: .cghidEventTap)
            }
        }
    }

    /// Releases every currently held key and mouse button immediately (called on Esc×2 stop).
    @discardableResult
    public func releaseAllHeldInputs() -> Int {
        let (keys, buttons) = tracker.drainAll()
        for code in keys {
            if let up = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false) {
                up.post(tap: .cghidEventTap)
            }
        }
        let loc = CGEvent(source: nil)?.location ?? .zero
        for btn in buttons {
            let eventType: CGEventType = btn == "right" ? .rightMouseUp : .leftMouseUp
            let mouseBtn: CGMouseButton = btn == "right" ? .right : .left
            if let up = CGEvent(mouseEventSource: nil, mouseType: eventType, mouseCursorPosition: loc, mouseButton: mouseBtn) {
                up.post(tap: .cghidEventTap)
            }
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
