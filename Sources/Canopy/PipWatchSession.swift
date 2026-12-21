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
                  let active = NSWorkspace.shared.frontmostApplication,
                  active.processIdentifier == pid, active.launchDate == launched, active.bundleIdentifier == bundle,
                  !active.isTerminated, !active.isHidden else { return false }
            return true
        }
        return eligible() ? eligible : nil
    }

    static func install(pid: pid_t, changed: @escaping PipWatchFocus.Callback) -> PipWatchFocus.Callback? {
        guard let removeFocus = PipWatchFocus.install(pid: pid, changed: changed) else { return nil }
        let workspace = NSWorkspace.shared.notificationCenter
        let workspaceEvents = [NSWorkspace.didActivateApplicationNotification,
                               NSWorkspace.sessionDidResignActiveNotification,
                               NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification]
        let workspaceTokens = workspaceEvents.map { event in
            workspace.addObserver(forName: event, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { changed() }
            }
        }
        let distributed = DistributedNotificationCenter.default()
        let lock = distributed.addObserver(forName: Notification.Name("com.apple.screenIsLocked"),
                                           object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { changed() }
        }
        return {
            removeFocus()
            for token in workspaceTokens { workspace.removeObserver(token) }
            distributed.removeObserver(lock)
        }
    }
}
