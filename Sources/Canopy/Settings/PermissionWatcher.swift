import AppKit
import CanopyBrainClient
import Combine
import CoreGraphics

/// The real macOS answer, read again every second while a screen is open.
/// It never asks for anything by itself.
@MainActor
final class PermissionWatcher: ObservableObject {
    static let interval = Duration.seconds(1)

    @Published private(set) var snapshot: PermissionSnapshot
    @Published private var asked: Set<CanopyPermission> = []
    @Published private var showsWindowNames = false
    private var requesting: Set<CanopyPermission> = []
    private let history: PermissionGrantHistory
    private let read: @MainActor () -> PermissionSnapshot
    private let request: @MainActor (CanopyPermission) async -> Void
    private let windowNames: @MainActor () -> Bool

    init(history: PermissionGrantHistory,
         read: @escaping @MainActor () -> PermissionSnapshot = { PermissionManager.currentSnapshot() },
         request: @escaping @MainActor (CanopyPermission) async -> Void = { await PermissionManager.ask(for: $0) },
         windowNames: @escaping @MainActor () -> Bool = PermissionWatcher.seesOtherWindowNames) {
        self.history = history
        self.read = read
        self.request = request
        self.windowNames = windowNames
        snapshot = read()
        history.record(snapshot)
    }

    func refresh() {
        let next = read()
        if next != snapshot { snapshot = next }
        history.record(next)
        let granted = asked.filter { next.isGranted($0) }
        if !granted.isEmpty { asked.subtract(granted) }
        let names = !next.screenRecording && asked.contains(.screenRecording) && windowNames()
        if names != showsWindowNames { showsWindowNames = names }
    }

    /// Runs for as long as the screen that started it is open.
    func watch() async {
        while !Task.isCancelled {
            refresh()
            try? await Task.sleep(for: Self.interval)
        }
    }

    /// Call only from a button the user pressed.
    func ask(_ permission: CanopyPermission) async {
        guard requesting.insert(permission).inserted else { return }
        defer { requesting.remove(permission) }
        await request(permission)
        asked.insert(permission)
        refresh()
    }

    func state(_ permission: CanopyPermission) -> OnboardingPermission {
        if permission == .accessibility, snapshot.accessibilityChosenAppsOnly { return .chosenAppsOnly }
        if snapshot.isGranted(permission) { return .allowed }
        if permission == .screenRecording, showsWindowNames { return .needsReopen }
        if history.belongsToOlderBuild(permission, in: snapshot) { return .olderCopy }
        if history.wasGranted(permission) { return .revoked }
        if permission == .microphone && snapshot.microphoneDenied { return .denied }
        return asked.contains(permission) ? .waiting : .missing
    }

    /// macOS gives other apps' window names only after Screen Recording was allowed.
    /// Seeing one while macOS still says no to this process means it needs a restart.
    static func seesOtherWindowNames() -> Bool {
        let own = ProcessInfo.processInfo.processIdentifier
        let apps = Set(NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.map(\.processIdentifier))
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { window in
            guard let pid = window[kCGWindowOwnerPID as String] as? pid_t, pid != own, apps.contains(pid),
                  window[kCGWindowLayer as String] as? Int == 0,
                  let name = window[kCGWindowName as String] as? String else { return false }
            return !name.isEmpty
        }
    }
}
