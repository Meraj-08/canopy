import AppKit
import CanopyBrainClient
import CoreServices
import SwiftUI

@MainActor
final class CanopyAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    // The same session backs the assistant, Workspace, Settings and menu extra.
    private lazy var preferences: Preferences? = {
        guard Self.isInstalledApp else { return nil }
        return Preferences(defaults: .standard, modelExists: RetiredModels.exists)
    }()
    private(set) lazy var liveSession = LiveSessionController(preferences: preferences, modelExists: RetiredModels.exists)
    private let telemetry = TelemetryDashboardModel()
    private let annotations = AnnotationCanvasWindow()
    private var workspaceWindow: NSWindow?
    private var setupWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var telemetryWindow: NSWindow?
    private var historyWindow: NSWindow?
    private static let isInstalledApp = Bundle.main.executableURL?.lastPathComponent == "Canopy"

    // One of each, shared by the introduction and Settings.
    private lazy var onboardingStore = OnboardingStore(defaults: liveSession.defaults)
    private lazy var permissions = PermissionWatcher(history: PermissionGrantHistory(defaults: liveSession.defaults))
    private lazy var choices = AppChoices(defaults: liveSession.defaults, conversations: liveSession.conversations)
    private lazy var connections = ModelConnections(
        session: liveSession,
        checks: LiveSessionController.locateRepoRoot().map { LiveModelChecks(root: $0, secrets: liveSession.keychain) }
            ?? MissingModelChecks() as any ModelChecking
    )
    private var settingsHost: SettingsHost?
    private var reopening = false
    private lazy var updates = UpdateCheckService(
        defaults: liveSession.defaults, installer: UpdateInstaller.installed(),
        networkAllowed: { [weak self] in
            guard let self, self.productionE2ERunner == nil else { return false }
            return !self.liveSession.preferences.unreadable && !self.liveSession.plannerLocalOnly
        }
    )
    private lazy var history = HistoryModel(store: liveSession.conversations)
    /// The app the user had open before Canopy came forward. Only to go back to it for the first task.
    private var lastApp: NSRunningApplication?
    private var appChanges: NSObjectProtocol?
    private var productionE2ERunner: ProductionE2ERunner?

    private(set) lazy var assistant = AssistantPanelController(
        liveSession: liveSession,
        openWorkspace: { [weak self] in self?.openWorkspace() },
        openHistory: { [weak self] in self?.openHistory() },
        openSettings: { [weak self] in self?.openSettings() },
        requestLaunchListening: { [weak self] in self?.listenOnOpenIfReady(true) }
    )
    private(set) lazy var shortcut = AssistantShortcutController(
        assistant: assistant, session: liveSession
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        let openedByUser = CanopyOpenEvent.allowsListening(NSAppleEventManager.shared().currentAppleEvent,
                                                          active: NSApp.isActive)
        if preferences?.unreadable == true {
            openSettings()
            return
        }
        start()
        do {
            if let configuration = try ProductionE2ERunner.configuration() {
                let runner = ProductionE2ERunner(configuration: configuration, session: liveSession)
                productionE2ERunner = runner
                Task { await runner.run() }
            } else {
                listenOnOpenIfReady(openedByUser)
                Task { await updates.checkAutomaticallyIfDue() }
            }
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            NSApp.terminate(nil)
        }
    }

    private func start() {
        let place = OnboardingHost.placeAtLaunch(preferences: liveSession.preferences, store: onboardingStore)
        lastApp = NSWorkspace.shared.frontmostApplication.flatMap { Self.isCanopy($0) ? nil : $0 }
        appChanges = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, !Self.isCanopy(app) else { return }
            MainActor.assumeIsolated {
                self?.lastApp = app
                self?.liveSession.backgroundAppActivated(app.processIdentifier)
            }
        }
        assistant.start()
        if !choices.showPip { assistant.hide(animated: false) }
        if let place { present(onboardingWindow(startingAt: place)) }
        shortcut.start()
        refreshReadiness()
    }

    nonisolated private static func isCanopy(_ app: NSRunningApplication) -> Bool {
        app.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }

    /// Only the button on the "couldn’t read your saved settings" page comes here.
    private func startFresh() -> Bool {
        guard liveSession.preferences.startFresh() else { return false }
        settingsWindow?.close()
        settingsWindow = nil
        settingsHost = nil
        start()
        return true
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { await updates.checkAutomaticallyIfDue() }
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
        if CanopyOpenEvent.allowsListening(NSAppleEventManager.shared().currentAppleEvent, active: sender.isActive) {
            assistant.activate(deliberateReopen: true)
        } else if !assistant.isVisible {
            assistant.showCompact()
        }
        return false
    }

    private func listenOnOpenIfReady(_ deliberateOpen: Bool) {
        guard Self.isInstalledApp, productionE2ERunner == nil, deliberateOpen,
              !liveSession.preferences.unreadable, setupWindow?.isVisible != true else { return }
        liveSession.launchVoiceSuppressed = false
        liveSession.listenOnDeliberateOpen(optedIn: choices.listenOnOpen)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        if let appChanges { NSWorkspace.shared.notificationCenter.removeObserver(appChanges) }
        shortcut.stop()
        assistant.stop()
        annotations.canvas.cancelActiveDrawing()
        liveSession.shutdownOnQuit()
        if !reopening { updates.installOnQuit() }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: "").target = self
        return menu
    }

    @objc func showAssistant() {
        assistant.activate()
    }

    @objc func openCommandPanel() {
        assistant.showExpanded()
    }

    func openAnnotations() { annotations.open() }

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
        liveSession.responseTiming.registerPresentationWindow(window, for: .workspace)
        return window
    }

    /// Settings > General > Show the introduction again. It changes nothing that is saved.
    @objc func openSetup() {
        present(onboardingWindow(startingAt: nil))
    }

    func onboardingWindow(startingAt place: OnboardingStep?) -> NSWindow {
        if let setupWindow { return setupWindow }
        let host = OnboardingHost(
            session: liveSession, connections: connections, permissions: permissions, store: onboardingStore,
            runner: PanelTaskRunner(session: liveSession, showPanel: { [weak self] in self?.assistant.showExpanded() },
                                    lastApp: { [weak self] in self?.lastApp }),
            startingAt: place, shortcut: { [weak self] in self?.shortcut.active })
        host.close = { [weak self] in self?.setupWindow?.close() }
        Self.configureActivation(host, choices: choices, shortcut: shortcut) { [weak self] in
            self?.assistant.activate(deliberateReopen: true)
        }
        host.reopen = { [weak self] in self?.reopenCanopy() }
        host.openSettings = { [weak self] in self?.openSettings() }
        host.openVoice = { [weak self] in
            self?.liveSession.requestVoiceSettings()
            self?.openSettings()
        }
        let window = makeWindow("Canopy Settings", content: OnboardingHostView(host: host))
        window.delegate = self
        window.styleMask.remove(.resizable)
        window.setContentSize(Theme.Size.onboarding)
        window.center()
        setupWindow = window
        liveSession.responseTiming.registerPresentationWindow(window, for: .onboarding)
        return window
    }

    static func configureActivation(_ host: OnboardingHost, choices: AppChoices,
                                    shortcut: AssistantShortcutController, show: @escaping () -> Void) {
        var pending: (() -> Void)? = show
        host.configureActivation(choices: choices, shortcut: shortcut) {
            let show = pending
            pending = nil
            show?()
        }
    }

    /// macOS gives some permissions only to a fresh start. The new copy opens after this one has closed.
    private func reopenCanopy() {
        guard Self.isInstalledApp else { return }
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sh")
        helper.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do /bin/sleep 0.2; done; /usr/bin/open \"$2\"",
                            "canopy-reopen", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath]
        // Without it Canopy would only quit.
        guard (try? helper.run()) != nil else { return }
        reopening = true
        NSApp.terminate(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === workspaceWindow {
            if liveSession.workspaceRecording && liveSession.reviewedVoice.isActive { liveSession.reviewedVoice.stop() }
            liveSession.workspaceRecording = false
            return
        }
        guard window === setupWindow else { return }
        setupWindow = nil
        liveSession.responseTiming.registerPresentationWindow(nil, for: .onboarding)
        if window.isVisible { showPipIfWanted() }
    }

    @objc func openSettings() {
        let isOpen = settingsWindow?.isVisible == true
        let window = settingsWindowForPresentation()
        if !isOpen { settingsHost?.open() }
        present(window)
    }

    func settingsWindowForPresentation() -> NSWindow {
        if let settingsWindow { return settingsWindow }
        let session = liveSession
        let scratch = FileManager.default.temporaryDirectory.appending(path: "canopy-no-data-\(UUID().uuidString)")
        let store = Self.isInstalledApp ? DataRemovalStore.live() : DataRemovalStore(
            conversationsDirectory: scratch, runHistoryDirectory: scratch, notesStore: InMemorySecretStore(), apiKeysStore: session.keychain)
        let host = SettingsHost(
            session: session, shortcut: shortcut, connections: connections, permissions: permissions, choices: choices,
            login: OpenAtLoginService(), updates: updates, removal: DataRemovalService(store: store),
            hasActivity: { [telemetry] in telemetry.refresh(); return !telemetry.receipts.isEmpty })
        host.actions = .init(
            showPip: { [weak self] on in on ? self?.assistant.showCompact() : self?.assistant.hide() },
            introduction: { [weak self] in self?.openSetup() },
            history: { [weak self] in self?.openHistory() },
            historyChanged: { [weak self] in if self?.historyWindow != nil { self?.history.refresh() } },
            activity: { [weak self] in self?.openTelemetry() },
            reopen: { [weak self] in self?.reopenCanopy() })
        settingsHost = host
        let window = makeWindow("Canopy Settings", content: SettingsHostView(host: host) { [weak self] in self?.startFresh() ?? false })
        window.styleMask.remove(.resizable)
        window.setContentSize(Theme.Size.settings)
        window.center()
        settingsWindow = window
        return window
    }

    func openHistory() {
        if historyWindow == nil {
            // Fills the panel. The user reads it and sends it.
            history.onReuse = { [weak self] text, isPrivate in
                guard let self else { return }
                if isPrivate { self.liveSession.conversations.setPrivate(true) }
                self.liveSession.draft.load(text)
                self.assistant.showExpanded()
            }
            let window = makeWindow("History", content: HistoryView(model: history))
            window.setContentSize(Theme.Size.history)
            window.contentMinSize = Theme.Size.history
            window.sharingType = .none
            window.center()
            historyWindow = window
        }
        history.refresh()
        present(historyWindow)
    }

    func openTelemetry() {
        if telemetryWindow == nil {
            telemetry.bind(to: liveSession)
            telemetryWindow = makeWindow("Activity details", content: TelemetryDashboardView(model: telemetry) {
                [weak self] in
                let inputMs = ResponseTiming.currentUserInputEventMs()
                self?.liveSession.stopTask(
                    stopTiming: .init(inputMs: inputMs, surface: .telemetryDashboard)
                )
            })
            liveSession.responseTiming.registerPresentationWindow(telemetryWindow, for: .telemetryDashboard)
        }
        telemetry.responseTimes = liveSession.responseTiming.samples(includeCoreEmpty: true)
        telemetry.watchLines = liveSession.pipWatch.tally.lines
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

    /// Pip stays away when the user turned "Show Pip on screen" off.
    private func showPipIfWanted() {
        if choices.showPip { assistant.showCompact() }
    }

    private func present(_ window: NSWindow?) {
        // Not before the saved settings could be read.
        if !liveSession.preferences.unreadable { showPipIfWanted() }
        NSApp.activate()
        if window?.isMiniaturized == true { window?.deminiaturize(nil) }
        window?.makeKeyAndOrderFront(nil)
    }
}

enum CanopyOpenEvent {
    static func allowsListening(_ event: NSAppleEventDescriptor?, active: Bool) -> Bool {
        guard let event, event.eventClass == AEEventClass(kCoreEventClass) else { return false }
        func has(_ keyword: AEKeyword) -> Bool {
            event.paramDescriptor(forKeyword: keyword) != nil || event.attributeDescriptor(forKeyword: keyword) != nil
        }
        guard !has(AEKeyword(keyAELaunchedAsLogInItem)), !has(AEKeyword(keyAELaunchedAsServiceItem)) else { return false }
        switch event.eventID {
        case AEEventID(kAEOpenApplication):
            return active
        case AEEventID(kAEReopenApplication):
            // A background opener can explicitly request that no activation accompany the event.
            let keyword = AEKeyword(kAEApplicationActivationExpected)
            return (event.paramDescriptor(forKeyword: keyword) ??
                    event.attributeDescriptor(forKeyword: keyword))?.booleanValue ?? active
        default:
            return false
        }
    }
}
