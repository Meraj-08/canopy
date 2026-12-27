import AppKit
import ApplicationServices
import CanopyBrainClient
import CoreGraphics

@MainActor
enum PipWatchSession {
    typealias Eligible = @MainActor @Sendable () -> Bool
    typealias Bind = @MainActor (DesktopTarget) -> Eligible?

    private static func unlocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session["kCGSSessionOnConsoleKey"] as? Bool == true,
              session["kCGSessionLoginDoneKey"] as? Bool == true else { return false }
        guard let locked = session["CGSSessionScreenIsLocked"] else { return true }
        return locked as? Bool == false
    }

    static func bind(_ target: DesktopTarget) -> Eligible? {
        let pid = target.pid
        let bundle = target.bundle
        guard let app = NSRunningApplication(processIdentifier: pid), let launched = app.launchDate else { return nil }
        let eligible: Eligible = {
            guard unlocked(), AXIsProcessTrusted(),
                  let active = NSRunningApplication(processIdentifier: pid),
                  active.processIdentifier == pid, active.launchDate == launched, active.bundleIdentifier == bundle,
                  !active.isTerminated, !active.isHidden else { return false }
            return true
        }
        return eligible() ? eligible : nil
    }

    static func install(pid: pid_t, stopped: @escaping PipWatchEvents.Stop) -> PipWatchFocus.Callback? {
        // Standalone Watch has no Drive monitor. Never consume events or inspect characters.
        var escape: TimeInterval?
        let checkEscape: @MainActor (NSEvent) -> Void = { event in
            guard event.keyCode == 53, !event.isARepeat else { return }
            if let last = escape, (0...1).contains(event.timestamp - last) { stopped(.unavailable) }
            escape = event.timestamp
        }
        let local = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { checkEscape(event) }
            return event
        }
        let global = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { checkEscape(event) }
        }
        guard let local, let global else {
            if let local { NSEvent.removeMonitor(local) }
            if let global { NSEvent.removeMonitor(global) }
            return nil
        }
        let workspace = NSWorkspace.shared.notificationCenter
        let workspaceEvents = [NSWorkspace.activeSpaceDidChangeNotification,
                               NSWorkspace.didHideApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                               NSWorkspace.sessionDidResignActiveNotification,
                               NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification,
                               NSWorkspace.screensDidSleepNotification]
        let workspaceTokens = workspaceEvents.map { event in
            workspace.addObserver(forName: event, object: nil, queue: .main) { notification in
                if event == NSWorkspace.didHideApplicationNotification || event == NSWorkspace.didTerminateApplicationNotification {
                    guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                          app.processIdentifier == pid else { return }
                }
                MainActor.assumeIsolated {
                    stopped(event == NSWorkspace.didTerminateApplicationNotification ? .appQuit : .unavailable)
                }
            }
        }
        let distributed = DistributedNotificationCenter.default()
        let lock = distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                                           object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { stopped(.unavailable) }
        }
        return {
            NSEvent.removeMonitor(local)
            NSEvent.removeMonitor(global)
            for token in workspaceTokens { workspace.removeObserver(token) }
            distributed.removeObserver(lock)
        }
    }
}

// AX notifications carry no trusted status. Always re-read the pinned tree.
@MainActor
enum PipWatchEvents {
    typealias Callback = PipWatchFocus.Callback
    typealias Install = @MainActor (pid_t, PipWatchHandle, @escaping Callback, @escaping Callback) -> Callback?
    typealias Stop = @MainActor @Sendable (PipWatchStop) -> Void
    private static var handlers: [ObjectIdentifier: (Callback, Stop)] = [:]

    nonisolated static func revokes(_ name: CFString) -> Bool {
        stopReason(name) != nil
    }

    private static let callback: AXObserverCallback = { observer, _, name, _ in
        let id = ObjectIdentifier(observer)
        let reason = PipWatchEvents.stopReason(name)
        MainActor.assumeIsolated {
            guard let (wake, revoke) = PipWatchEvents.handlers[id] else { return }
            if let reason { revoke(reason) } else { wake() }
        }
    }

    nonisolated static func stopReason(_ name: CFString) -> PipWatchStop? {
        if CFEqual(name, kAXUIElementDestroyedNotification as CFString) { return .windowClosed }
        if CFEqual(name, kAXWindowMiniaturizedNotification as CFString) { return .windowMinimized }
        return nil
    }

    static func install(pid: pid_t, handle: PipWatchHandle, wake: @escaping Callback,
                        revoke: @escaping Stop) -> Callback? {
        guard let root = handle.lineage.first?.element else { return nil }
        var result: AXObserver?
        guard AXObserverCreate(pid, callback, &result) == .success, let observer = result else { return nil }
        let id = ObjectIdentifier(observer)
        handlers[id] = (wake, revoke)
        var subscriptions: [(AXUIElement, CFString)] = []
        func subscribe(_ node: AXUIElement, _ name: String) {
            if AXObserverAddNotification(observer, node, name as CFString, nil) == .success {
                subscriptions.append((node, name as CFString))
            }
        }
        for node in [root, handle.element, handle.progress].compactMap({ $0 }) {
            subscribe(node, kAXUIElementDestroyedNotification)
            subscribe(node, kAXValueChangedNotification)
            subscribe(node, kAXTitleChangedNotification)
        }
        subscribe(root, kAXWindowMiniaturizedNotification)
        subscribe(root, kAXMovedNotification)
        subscribe(root, kAXResizedNotification)
        if CFEqual(root, handle.element) { subscribe(root, kAXLayoutChangedNotification) }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        return {
            handlers[id] = nil
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            for (node, name) in subscriptions { AXObserverRemoveNotification(observer, node, name) }
        }
    }
}
