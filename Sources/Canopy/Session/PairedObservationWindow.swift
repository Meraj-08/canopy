import AppKit
import ApplicationServices
import CanopyBrainClient
import Combine

struct PairedObservationWindowOffer {
    let task: UUID
    let agent: PairedObservationConsent.Agent
    let target: DesktopTarget
    let scope: WindowCaptureScope
    let name: String
    let consent: UUID
}

@MainActor
final class PairedObservationWindow {
    let offer: PairedObservationWindowOffer
    private let cancelAX: PipWatchFocus.Callback
    private var activation: AnyCancellable?

    init?(offer: PairedObservationWindowOffer, revoke: @escaping PipWatchFocus.Callback) {
        guard let window = offer.target.window,
              let cancelAX = PairedWindowEvents.install(pid: offer.target.pid, window: window, revoke: revoke)
        else { return nil }
        self.offer = offer
        self.cancelAX = cancelAX
        let targetPID = offer.target.pid
        activation = NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: DispatchQueue.main)
            .sink { event in
                guard let application = event.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      application.processIdentifier == targetPID else {
                    revoke()
                    return
                }
            }
    }

    func stop() {
        activation?.cancel()
        activation = nil
        cancelAX()
    }
}

@MainActor
private enum PairedWindowEvents {
    private static var callbacks: [ObjectIdentifier: PipWatchFocus.Callback] = [:]

    private static let callback: AXObserverCallback = { observer, _, _, _ in
        let key = ObjectIdentifier(observer)
        MainActor.assumeIsolated { PairedWindowEvents.callbacks[key]?() }
    }

    static func install(pid: pid_t, window: AXUIElement,
                        revoke: @escaping PipWatchFocus.Callback) -> PipWatchFocus.Callback? {
        var reference: AXObserver?
        guard AXObserverCreate(pid, callback, &reference) == .success,
              let observer = reference else { return nil }
        let app = AXUIElementCreateApplication(pid)
        let changes: [(AXUIElement, CFString)] = [
            (app, kAXFocusedWindowChangedNotification as CFString),
            (window, kAXUIElementDestroyedNotification as CFString),
            (window, kAXWindowMiniaturizedNotification as CFString),
            (window, kAXMovedNotification as CFString),
            (window, kAXResizedNotification as CFString),
            (window, kAXTitleChangedNotification as CFString),
        ]
        var subscriptions: [(AXUIElement, CFString)] = []
        for (node, notification) in changes {
            guard AXObserverAddNotification(observer, node, notification, nil) == .success else {
                for (registered, name) in subscriptions { AXObserverRemoveNotification(observer, registered, name) }
                return nil
            }
            subscriptions.append((node, notification))
        }
        let id = ObjectIdentifier(observer)
        let registered = subscriptions
        callbacks[id] = revoke
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        return {
            callbacks[id] = nil
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
            for (node, name) in registered { AXObserverRemoveNotification(observer, node, name) }
        }
    }
}
