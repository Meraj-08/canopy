import AppKit
import CanopyBrainClient
import SwiftUI

@MainActor
final class CanopyAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var setupModel: FirstRunSetupModel?
    // The same session backs the assistant, Workspace, Settings and menu extra.
    private lazy var preferences: Preferences? = {
        guard Bundle.main.executableURL?.lastPathComponent == "Canopy" else { return nil }
        let prior = FileManager.default.fileExists(atPath: URL.applicationSupportDirectory.appending(path: "Canopy").path)
        return Preferences(defaults: .standard, hasPriorData: prior)
    }()
    private(set) lazy var liveSession = LiveSessionController(preferences: preferences)
    private let telemetry = TelemetryDashboardModel()
    private var workspaceWindow: NSWindow?
    private var setupWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var telemetryWindow: NSWindow?

    private(set) lazy var assistant = AssistantPanelController(
        liveSession: liveSession,
        openWorkspace: { [weak self] in self?.openWorkspace() },
        openSetup: { [weak self] in self?.openSetup() },
        openSettings: { [weak self] in self?.openSettings() }
    )
    private(set) lazy var shortcut = AssistantShortcutController(
        assistant: assistant, session: liveSession
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        if preferences?.unreadable == true {
            openSettings()
            return
        }
        let setup = startupWindow(
            defaults: .standard,
            hasPriorData: FileManager.default.fileExists(atPath: URL.applicationSupportDirectory.appending(path: "Canopy").path)
        )
        assistant.start()
        if let setup { present(setup) }
        shortcut.start()
        refreshReadiness()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshReadiness()
    }

    /// Writes the current redacted, allowlist-only app readiness snapshot without
    /// reading credentials, probing any network endpoint, or prompting for permissions.
    @discardableResult
    func refreshReadiness(
        defaults: UserDefaults = .standard,
        permissions: PermissionSnapshot = PermissionManager.currentSnapshot(),
        to url: URL = CanopyReadinessStore.defaultURL,
        now: Date = Date()
    ) -> CanopyAppReadiness {
        PermissionGrantHistory(defaults: defaults).record(permissions)
        let snapshot = CanopyDiagnosticsModel.snapshot(
            liveSession: liveSession,
            defaults: defaults,
            permissions: permissions,
            shortcut: shortcut.readiness
        )
        let readiness = CanopyAppReadiness(snapshot: snapshot, now: now)
        try? CanopyReadinessStore.write(readiness, to: url)
        return readiness
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        assistant.rememberDockReopen(at: NSEvent.mouseLocation)
        assistant.showCompact()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        setupModel?.rememberSetup()
        shortcut.stop()
        assistant.stop()
        liveSession.shutdownOnQuit()
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let show = menu.addItem(withTitle: "Show Assistant", action: #selector(showAssistant), keyEquivalent: "")
        show.target = self
        let panel = menu.addItem(withTitle: "Open Command Panel", action: #selector(openCommandPanel), keyEquivalent: "")
        panel.target = self
        let workspace = menu.addItem(withTitle: "Open Workspace", action: #selector(openWorkspace), keyEquivalent: "")
        workspace.target = self
        return menu
    }

    @objc func showAssistant() {
        assistant.showCompact()
    }

    @objc func openCommandPanel() {
        assistant.showExpanded()
    }

    @objc func openWorkspace() {
        present(workspaceWindowForPresentation())
    }

    func workspaceWindowForPresentation() -> NSWindow {
        if let workspaceWindow { return workspaceWindow }
        let window = makeWindow("Canopy", content: WorkspaceView(
            liveSession: liveSession,
            shortcut: shortcut,
            openAssistant: { [weak self] in self?.openCommandPanel() },
            openSettings: { [weak self] in self?.openSettings() }
        ))
        let visible = window.screen?.visibleFrame.size ?? CGSize(width: 1080, height: 800)
        let titleHeight = window.frame.height - window.contentLayoutRect.height
        window.contentMinSize = NSSize(width: 740, height: 560)
        window.setContentSize(NSSize(width: min(1080, visible.width), height: min(760, visible.height - titleHeight)))
        window.sharingType = .none
        window.delegate = self
        window.center()
        workspaceWindow = window
        return window
    }

    func startupWindow(defaults: UserDefaults, hasPriorData: Bool,
                       makeModel: (() -> FirstRunSetupModel)? = nil) -> NSWindow? {
        if defaults === UserDefaults.standard, let preferences {
            guard !preferences.unreadable, preferences.value.step != .finished else { return nil }
        } else if !FirstRunSetupModel.shouldPresentSetup(defaults: defaults, hasPriorData: hasPriorData) {
            return nil
        }
        return setupWindowForPresentation { makeModel?() ?? OnboardingView.makeModel(autoResume: true, preferences: self.preferences) }
    }

    func openSetup() {
        present(setupWindowForPresentation())
    }

    func setupWindowForPresentation(makeModel: (() -> FirstRunSetupModel)? = nil) -> NSWindow {
        if let setupWindow { return setupWindow }
        let model = makeModel?() ?? OnboardingView.makeModel(preferences: preferences)
        setupModel = model
        let window = makeWindow("Canopy Setup", content: OnboardingView(model: model, session: liveSession) {
            [weak self] in self?.setupWindow?.close()
        })
        window.delegate = self
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.styleMask.insert(.fullSizeContentView)
        window.contentMinSize = NSSize(width: 540, height: 460)
        window.contentMaxSize = NSSize(width: 540, height: 800)
        window.setContentSize(NSSize(width: 540, height: min(690, window.screen?.visibleFrame.height ?? 690)))
        window.center()
        setupWindow = window
        return window
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === workspaceWindow {
            if liveSession.workspaceRecording && liveSession.reviewedVoice.isActive { liveSession.reviewedVoice.stop() }
            liveSession.workspaceRecording = false
            return
        }
        guard window === setupWindow else { return }
        setupModel?.rememberSetup()
        setupModel = nil
        setupWindow = nil
        if window.isVisible { assistant.showCompact() }
    }

    func openSettings() {
        present(settingsWindowForPresentation())
    }

    func settingsWindowForPresentation() -> NSWindow {
        if let settingsWindow { return settingsWindow }
        let window = makeWindow("Canopy Settings", content: CanopySettingsView(liveSession: liveSession, shortcut: shortcut))
        window.styleMask.remove(.resizable)
        settingsWindow = window
        return window
    }

    func openTelemetry() {
        if telemetryWindow == nil {
            telemetryWindow = makeWindow("Canopy Telemetry & Safety", content: TelemetryDashboardView(model: telemetry) {
                [weak self] in self?.liveSession.emergencyStop()
            })
        }
        telemetry.syncFromLiveSession(spentUSD: liveSession.spentUSD, maxUSD: liveSession.maxUSD,
                                      redactionCount: liveSession.redactionCount)
        present(telemetryWindow)
    }

    private func makeWindow<Content: View>(_ title: String, content: Content) -> NSWindow {
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: host.fittingSize),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable],
                              backing: .buffered, defer: false)
        window.title = title
        window.isRestorable = false
        window.collectionBehavior = [.moveToActiveSpace]
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.center()
        return window
    }

    private func present(_ window: NSWindow?) {
        assistant.showCompact()
        NSApp.activate()
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }
}
