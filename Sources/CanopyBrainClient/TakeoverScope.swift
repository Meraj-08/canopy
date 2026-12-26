import AppKit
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
    /// One workspace lookup per event, independent of the number of queued apps.
    var frontmostPID: @Sendable () -> pid_t?
    /// Every on-screen window, front to back, as CGWindowList reports it.
    var windows: @Sendable () -> [[String: Any]]?

    static let live = TouchProbe(frontmostPID: {
        // Per-app AX timeouts can add up to more than the event tap heartbeat.
        NSWorkspace.shared.frontmostApplication?.processIdentifier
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
        func appMenu() -> Bool {
            guard menuBar, !statusItem else { return false }
            guard let pid = frontmostPID() else { return true }
            return pids.contains(pid)
        }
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
        if let pid = frontmostPID() { return pids.contains(pid) }
        // If the workspace has no frontmost app, check the first ordinary window.
        let front = windows()?.first {
            ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 &&
                ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value != own
        }
        guard let owner = (front?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value else { return true }
        return pids.contains(owner)
    }
}
