import ApplicationServices
import CoreGraphics

/// Whose input ends Pip's turn.
///
/// Pip can work in a window behind the one the user is using. Input that never
/// reaches the app Pip works in is then ordinary work, not a takeover. The whole
/// process counts as the target: its sheets, menus and other windows share one
/// keyboard focus with the bound window.
package enum TakeoverScope: Equatable, Sendable {
    /// Any click, scroll, key or large pointer move. Used while a step needs the app in front.
    case everything
    /// Only input that reaches this process. Pointer movement alone touches nothing.
    case app(pid_t)
    /// A user can take over the active app or any still waiting for a turn.
    case apps(Set<pid_t>)
    /// No window is bound yet, in a mode that never uses the pointer or keyboard.
    case nothing
}

/// Decides whether one physical input reaches a process. An answer that cannot
/// be read always counts as reaching it.
struct TouchProbe: Sendable {
    /// Nil when the app does not answer.
    var isFrontmost: @Sendable (pid_t) -> Bool?
    /// Every on-screen window, front to back, as CGWindowList reports it.
    var windows: @Sendable () -> [[String: Any]]?

    static let live = TouchProbe(isFrontmost: { pid in
        // Runs on the input thread. Never use a system-wide element here: its
        // timeout applies to every Accessibility call in this process.
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.05)
        return app.bool(kAXFrontmostAttribute)
    }, windows: {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
    })

    private static let menuBarLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
    private static let statusLayer = Int(CGWindowLevelForKey(.statusWindow))

    func pointer(at point: CGPoint, reaches pid: pid_t, own: pid_t = getpid()) -> Bool {
        pointer(at: point, reachesAny: [pid], own: own)
    }

    func pointer(at point: CGPoint, reachesAny pids: Set<pid_t>, own: pid_t = getpid()) -> Bool {
        guard let rows = windows() else { return true }
        var menuBar = false, statusItem = false
        func appMenu() -> Bool { menuBar && !statusItem && pids.contains { isFrontmost($0) != false } }
        for row in rows {
            guard let bounds = row[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  let owner = (row[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let layer = (row[kCGWindowLayer as String] as? NSNumber)?.intValue else { return true }
            guard rect.contains(point) else { continue }
            if pids.contains(owner) { return true }
            // Canopy's overlay lets clicks through, so it cannot prove a click stopped there.
            // Neither can any other floating layer. Only an ordinary window can.
            if owner == own || (row[kCGWindowAlpha as String] as? NSNumber)?.doubleValue == 0 { continue }
            if layer == 0 { return appMenu() }
            if layer == Self.menuBarLayer { menuBar = true }
            if layer == Self.statusLayer { statusItem = true }
        }
        return appMenu()
    }

    func key(_ code: UInt16, flags: CGEventFlags, reaches pid: pid_t, own: pid_t = getpid()) -> Bool {
        key(code, flags: flags, reachesAny: [pid], own: own)
    }

    func key(_ code: UInt16, flags: CGEventFlags, reachesAny pids: Set<pid_t>, own: pid_t = getpid()) -> Bool {
        // The system app switcher takes Command-Tab. It is how people leave the target.
        if code == 48, flags.contains(.maskCommand), flags.isDisjoint(with: [.maskControl, .maskAlternate]) { return false }
        var unknown = false
        for pid in pids {
            guard let front = isFrontmost(pid) else { unknown = true; continue }
            if front { return true }
        }
        guard unknown else { return false }
        // A busy app cannot answer. The front window still shows who has the keyboard.
        let front = windows()?.first {
            ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 &&
                ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != own
        }
        guard let owner = (front?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return true }
        return pids.contains(owner)
    }
}
