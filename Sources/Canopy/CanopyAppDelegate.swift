import AppKit
import SwiftUI

@MainActor
final class CanopyAppDelegate: NSObject, NSApplicationDelegate {
    // The same session backs the assistant, Workspace, Settings and menu extra.
    private(set) lazy var liveSession = LiveSessionController()
    private let telemetry = TelemetryDashboardModel()
    private var workspaceWindow: NSWindow?
    private var setupWindow: NSWindow?
    private var settingsWindow: NSWindow?
    private var telemetryWindow: NSWindow?

    private(set) lazy var assistant = AssistantPanelController(
        liveSession: liveSession,
        openWorkspace: { [weak self] in self?.openWorkspace() },
        openSettings: { [weak self] in self?.openSettings() }
    )
    private(set) lazy var shortcut = AssistantShortcutController { [weak self] in
        self?.assistant.toggle()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        assistant.start()
        shortcut.start()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        assistant.showCompact()
        return false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationWillTerminate(_ notification: Notification) {
        shortcut.stop()
        assistant.stop()
        liveSession.shutdownOnQuit()
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let show = menu.addItem(withTitle: "Show Assistant", action: #selector(showAssistant), keyEquivalent: "")
        show.target = self
        let workspace = menu.addItem(withTitle: "Open Workspace", action: #selector(openWorkspace), keyEquivalent: "")
        workspace.target = self
        return menu
    }

    @objc func showAssistant() {
        assistant.showCompact()
    }

    @objc func openWorkspace() {
        if workspaceWindow == nil {
            workspaceWindow = makeWindow("Canopy", content: WorkspaceView(liveSession: liveSession))
        }
        present(workspaceWindow)
    }

    func openSetup() {
        if setupWindow == nil {
            setupWindow = makeWindow("Canopy Setup", content: OnboardingView { [weak self] in
                self?.setupWindow?.close()
            })
        }
        present(setupWindow)
    }

    func openSettings() {
        present(settingsWindowForPresentation())
    }

    func settingsWindowForPresentation() -> NSWindow {
        if let settingsWindow { return settingsWindow }
        let window = makeWindow("Canopy Settings", content: CanopySettingsView(liveSession: liveSession))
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
