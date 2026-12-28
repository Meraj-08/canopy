import ApplicationServices
import CoreFoundation
import Foundation
import os

/// AX notices for the one window pinned to an active task.
/// A notice can only mark that window's references stale. It never refreshes
/// them, never authorizes a write, and never decides the window is safe.
final class PinnedWindowWatch: @unchecked Sendable {
    enum Notice: Equatable {
        case moved, resized, focusedElement, value, layout, document, ignored

        init(_ name: CFString) {
            if CFEqual(name, kAXMovedNotification as CFString) { self = .moved }
            else if CFEqual(name, kAXResizedNotification as CFString) { self = .resized }
            else if CFEqual(name, kAXFocusedUIElementChangedNotification as CFString) { self = .focusedElement }
            else if CFEqual(name, kAXValueChangedNotification as CFString) { self = .value }
            else if CFEqual(name, kAXLayoutChangedNotification as CFString) { self = .layout }
            else if PinnedWindowWatch.documentNotices.contains(name as String) { self = .document }
            else { self = .ignored }
        }

        var retiresReference: Bool { self != .ignored }
    }

    private static let documentNotices = ["AXLoadComplete", "AXLayoutComplete", "AXSelectedChildrenChanged"]

    let pinnedPID: pid_t
    private let overlayPIDs: Set<pid_t>
    private let ownAction: @Sendable () -> Bool
    private let lock = NSLock()
    private let pinnedWindow: AXUIElement?
    private var tearDown: (() -> Void)?
    private var staleSince: Double?
    private var includesExternalNotice = false
    /// A stream may outlive the AX observer. A mixed batch containing any
    /// external notice must never be treated as the effect of our own write.
    let discardedNotices = OSAllocatedUnfairLock(initialState: (latest: -Double.infinity, external: -Double.infinity))
    /// Notices suppressed by the 100 ms install-burst settling window still
    /// fence local observation freshness without forcing executor refreshes.
    let settledNoticeAt = OSAllocatedUnfairLock(initialState: -Double.infinity)

    /// Called under lock. Keep the notice's own timestamp so a newer frame
    /// captured after the notice remains eligible when the watch is rearmed.
    private func discardPendingNotice() {
        guard let stamp = staleSince else { return }
        discardedNotices.withLock {
            $0.latest = max($0.latest, stamp)
            if includesExternalNotice { $0.external = max($0.external, stamp) }
        }
        includesExternalNotice = false
        staleSince = nil
    }

    private var settling = false
    private var stopped = false
    private var generation = 0
    /// Drops the burst caused by reading the window. A later notice still counts.
    private var quietUntil: ContinuousClock.Instant?

    init(pinnedPID: pid_t, window: AXUIElement? = nil, overlayPIDs: Set<pid_t>, ownAction: @escaping @Sendable () -> Bool) {
        self.pinnedPID = pinnedPID
        self.pinnedWindow = window
        self.overlayPIDs = overlayPIDs
        self.ownAction = ownAction
    }

    deinit { stop() }

    var isInstalled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tearDown != nil && !stopped
    }

    func isWatching(_ window: AXUIElement) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return tearDown != nil && !stopped && pinnedWindow == window
    }

    /// Subscribe, then ignore the install burst. `subscribe` returns the removal closure.
    @discardableResult
    func install(_ subscribe: () -> (() -> Void)?) -> Bool {
        stop()
        guard let cancel = subscribe() else { return false }
        lock.lock()
        stopped = false
        tearDown = cancel
        lock.unlock()
        rearm()
        return true
    }

    /// Drop every notice from installing the observer. A later notice still counts.
    func rearm() {
        let token: Int = {
            lock.lock()
            defer { lock.unlock() }
            guard !stopped else { return -1 }
            discardPendingNotice()
            generation += 1
            settling = true
            quietUntil = ContinuousClock.now + .milliseconds(100)
            return generation
        }()
        guard token >= 0 else { return }
        DispatchQueue.main.async { [weak self] in
            self?.endSettling(token: token)
        }
    }

    func endSettlingForTesting() { endSettling(token: nil) }

    func note(_ notice: Notice, sourcePID: pid_t, sourceWindow: AXUIElement? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, notice.retiresReference else { return }
        guard sourcePID == pinnedPID, !overlayPIDs.contains(sourcePID) else { return }
        // Document notices are registered on the application. Ignore only
        // known siblings. An unreadable owner might be our own subframe.
        if notice == .document, let pinnedWindow, let sourceWindow, sourceWindow != pinnedWindow { return }
        // Our own write must not refresh the task in a loop. Keep one mark for afterwards.
        if ownAction() {
            staleSince = max(staleSince ?? -Double.infinity, LocalWindowObservation.now)
            return
        }
        if notice != .document && (settling || quietUntil.map({ ContinuousClock.now < $0 }) == true) {
            let stamp = LocalWindowObservation.now
            settledNoticeAt.withLock { $0 = max($0, stamp) }
            return
        }
        includesExternalNotice = true
        staleSince = max(staleSince ?? -Double.infinity, LocalWindowObservation.now)
    }

    /// One coalesced mark. Nothing is cleared while this task's own write is still in flight.
    func takeStale(ownAction: Bool) -> Bool {
        takeStaleTimestamp(ownAction: ownAction) != nil
    }

    func takeStaleTimestamp(ownAction: Bool) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        if stopped || settling || ownAction { return nil }
        defer {
            staleSince = nil
            includesExternalNotice = false
        }
        return staleSince
    }

    /// Local evidence must pause even when own-action handling defers delivery.
    var hasUndeliveredNotice: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !stopped && staleSince != nil
    }

    func hasPendingStale(ownAction: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stopped || settling || ownAction { return false }
        return staleSince != nil
    }

    func stop() {
        let cancel: (() -> Void)? = {
            lock.lock()
            defer { lock.unlock() }
            stopped = true
            discardPendingNotice()
            settling = false
            generation += 1
            let cancel = tearDown
            tearDown = nil
            return cancel
        }()
        guard let cancel else { return }
        if Thread.isMainThread {
            cancel()
        } else {
            DispatchQueue.main.sync(execute: cancel)
        }
    }

    /// Watch the pinned application and window only. Canopy's overlay is another process.
    static func install(
        pid: pid_t,
        window: AXUIElement,
        browser: Bool,
        overlayPIDs: Set<pid_t>,
        ownAction: @escaping @Sendable () -> Bool
    ) -> PinnedWindowWatch? {
        let watch = PinnedWindowWatch(pinnedPID: pid, window: window, overlayPIDs: overlayPIDs, ownAction: ownAction)
        let installed = watch.install { watch.subscribe(pid: pid, window: window, browser: browser) }
        return installed ? watch : nil
    }

    private func endSettling(token: Int?) {
        lock.lock()
        if !stopped, token == nil || token == generation {
            settling = false
            if token == nil { quietUntil = nil }
        }
        lock.unlock()
    }

    private func subscribe(pid: pid_t, window: AXUIElement, browser: Bool) -> (() -> Void)? {
        guard Thread.isMainThread else { return nil }
        var created: AXObserver?
        guard AXObserverCreate(pid, Self.callback, &created) == .success, let observer = created else { return nil }
        let application = AXUIElementCreateApplication(pid)
        let notes: [(AXUIElement, CFString)] = [
            (window, kAXMovedNotification as CFString),
            (window, kAXResizedNotification as CFString),
            (window, kAXValueChangedNotification as CFString),
            (window, kAXLayoutChangedNotification as CFString),
            (application, kAXFocusedUIElementChangedNotification as CFString),
        ]
        var added: [(AXUIElement, CFString)] = []
        for (node, name) in notes {
            guard AXObserverAddNotification(observer, node, name, Unmanaged.passUnretained(self).toOpaque()) == .success else {
                for (node, name) in added { AXObserverRemoveNotification(observer, node, name) }
                return nil
            }
            added.append((node, name))
        }
        // Optional browser notifications. Unsupported ones must not tear down
        // the mandatory window subscriptions. AX also sends these for subframes.
        for name in browser ? Self.documentNotices : [] {
            if AXObserverAddNotification(observer, application, name as CFString,
                                         Unmanaged.passUnretained(self).toOpaque()) == .success {
                added.append((application, name as CFString))
            }
        }
        let source = AXObserverGetRunLoopSource(observer)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        return {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            for (node, name) in added { AXObserverRemoveNotification(observer, node, name) }
        }
    }

    private static let callback: AXObserverCallback = { _, element, name, refcon in
        guard let refcon else { return }
        let watch = Unmanaged<PinnedWindowWatch>.fromOpaque(refcon).takeUnretainedValue()
        var pid: pid_t = 0
        let source = AXUIElementGetPid(element, &pid) == .success ? pid : watch.pinnedPID
        let notice = Notice(name)
        var owner: AXUIElement?
        if notice == .document {
            AXUIElementSetMessagingTimeout(element, 0.04)
            owner = element.element(kAXWindowAttribute)
            if owner == nil, element.string(kAXRoleAttribute) == kAXWindowRole { owner = element }
        }
        watch.note(notice, sourcePID: source, sourceWindow: owner)
    }
}
