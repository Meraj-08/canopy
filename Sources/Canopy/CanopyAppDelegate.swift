import AppKit
import CanopyEngine
import CanopyBrainClient
import SwiftUI

@MainActor
final class CanopyAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var introduction: OnboardingLaunch?
    private var setupModel: FirstRunSetupModel?
    // The same session backs the assistant, Workspace, Settings and menu extra.
    private let startupDefaults: UserDefaults
    let initialIntroduction: OnboardingState?
    private(set) lazy var liveSession = LiveSessionController(defaults: startupDefaults)

    override convenience init() {
        self.init(defaults: .standard, hasPriorData: FileManager.default.fileExists(
            atPath: URL.applicationSupportDirectory.appending(path: "Canopy").path))
    }

    init(defaults: UserDefaults, hasPriorData: Bool) {
        // SwiftUI can construct MenuBarHost before applicationDidFinishLaunching.
        // Prepare compatibility keys before the delegate can expose any session.
        startupDefaults = defaults
        initialIntroduction = OnboardingLaunch.prepare(defaults: defaults, prior: hasPriorData)
        super.init()
    }

    private let activityArchive = ReceiptArchive()
    private lazy var telemetry = TelemetryDashboardModel(archive: activityArchive)
    private lazy var activity = SessionActivity(session: liveSession, model: telemetry,
                                                recorder: ActivityRecorder(archive: activityArchive))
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
        _ = activity
        assistant.start()
        shortcut.start()
        if let initialIntroduction { showIntroduction(initialIntroduction) }
        refreshReadiness()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        introduction?.refresh()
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
        introduction?.dismiss()
        introduction = nil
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
                       makeModel: () -> FirstRunSetupModel = { OnboardingView.makeModel(autoResume: true) }) -> NSWindow? {
        guard FirstRunSetupModel.shouldPresentSetup(defaults: defaults, hasPriorData: hasPriorData) else { return nil }
        return setupWindowForPresentation(makeModel: makeModel)
    }

    func openSetup() {
        if let setupWindow { present(setupWindow); return }
        if let state = OnboardingLaunch.prepare(defaults: liveSession.defaults, prior: true, manual: true) {
            showIntroduction(state)
        } else { openSettings() }
    }

    private func showIntroduction(_ state: OnboardingState) {
        let launch = OnboardingLaunch(state: state, session: liveSession)
        launch.screen.registeredShortcut = shortcut.active
        if let root = Bundle.main.resourceURL {
            let service = ModelConnectionService(repoRoot: root)
            launch.lookup = { account, credits in
                try await service.discover(checkOnline: account, creditsApprovedFor: credits)
            }
        }
        launch.close = { [weak self] in self?.setupWindow?.close() }
        launch.settings = { [weak self] in self?.openSettings() }
        launch.reopen = { [weak self] in
            guard let self, !self.liveSession.isRunning, !self.liveSession.liveEnabled else { return }
            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, error in
                if app != nil && error == nil { Task { @MainActor in NSApp.terminate(nil) } }
            }
        }
        introduction = launch
        let window = makeWindow("Canopy Setup", content: OnboardingHost(launch: launch))
        window.sharingType = .none
        window.delegate = self
        window.contentMinSize = Theme.Size.onboarding
        window.setContentSize(Theme.Size.onboarding)
        window.center()
        setupWindow = window
        present(window)
        if state.step == .model { launch.discover() }
    }

    func setupWindowForPresentation(makeModel: () -> FirstRunSetupModel = { OnboardingView.makeModel() }) -> NSWindow {
        if let setupWindow { return setupWindow }
        let model = makeModel()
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
        introduction?.dismiss()
        introduction = nil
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
            telemetryWindow = makeWindow(SessionActivity.title, content: TelemetryDashboardView(
                model: telemetry, onEmergencyStop: activity.stop))
        }
        telemetry.refresh()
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
