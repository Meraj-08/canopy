import CanopyEngine
import AppKit
import SwiftUI
import CanopyCore
import CanopyCursor
import CanopyAX
import CanopyDesktop
import CanopyBrainClient
import CanopyOverlay

@MainActor
final class MenuBarPopoverModel: ObservableObject {
    @Published var commandText = ""
}

@main
struct CanopyApp: App {
    @StateObject private var model = Workspace()
    @StateObject private var popover = MenuBarPopoverModel()
    @StateObject private var liveSession = LiveSessionController()
    @StateObject private var telemetryModel = TelemetryDashboardModel()
    @StateObject private var routineModel = RoutineLibraryModel()

    init() {
        if CommandLine.arguments.contains("--mascot-render-test") {
            exit(CanopyMascot.renderSmokeTest() ? 0 : 1)
        }
    }

    var body: some Scene {
        Window("Canopy", id: "main") {
            WorkspaceView(model: model, liveSession: liveSession)
                .onAppear { NSApp.activate(ignoringOtherApps: true) }
                .onDisappear { model.stop() }
                .task {
                    model.loadRunHistory()
                    if CommandLine.arguments.contains("--history-test") { await model.historySmokeTest() }
                    if CommandLine.arguments.contains("--guide-test") { await model.guideSmokeTest() }
                    if CommandLine.arguments.contains("--planner-test") { await model.plannerSmokeTest() }
                    if CommandLine.arguments.contains("--preflight-test") { await model.preflightSmokeTest() }
                    if CommandLine.arguments.contains("--document-test") { await model.documentSmokeTest() }
                    if CommandLine.arguments.contains("--routine-test") { await model.routineSmokeTest() }
                    if CommandLine.arguments.contains("--workflow-test") { await model.workflowSmokeTest() }
                    if CommandLine.arguments.contains("--engine-test") { await model.engineSmokeTest() }
                    if CommandLine.arguments.contains("--self-test") { await model.smokeTest() }
                    if CommandLine.arguments.contains("--desktop-test") { await model.desktopSmokeTest() }
                }
        }.windowResizability(.contentSize)

        Window("Canopy Setup", id: "onboarding") {
            OnboardingView {
                NSApp.keyWindow?.close()
            }
        }.windowResizability(.contentSize)

        Window("Canopy Telemetry & Safety", id: "telemetry") {
            TelemetryDashboardView(model: telemetryModel) {
                model.stop()
                liveSession.emergencyStop()
            }
            .onAppear {
                telemetryModel.syncFromLiveSession(
                    spentUSD: liveSession.spentUSD,
                    maxUSD: liveSession.maxUSD,
                    redactionCount: liveSession.redactionCount
                )
            }
        }.windowResizability(.contentSize)

        Window("Canopy Routine Library", id: "routines") {
            RoutineLibraryView(model: routineModel) { item, mode in
                guard !model.running, !liveSession.isRunning else { return }
                liveSession.sendCommand(item.commandPrompt, mode: mode)
            }
            .disabled(model.running || liveSession.isRunning)
        }.windowResizability(.contentSize)

        Settings {
            CanopySettingsView()
        }

        MenuBarExtra("Canopy", systemImage: "leaf.fill") {
            MenuBarHost(model: model, popover: popover, liveSession: liveSession)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarHost: View {
    @ObservedObject var model: Workspace
    @ObservedObject var popover: MenuBarPopoverModel
    @ObservedObject var liveSession: LiveSessionController
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 0) {
            MenuBarPopoverView(
                commandText: $popover.commandText,
                executionMode: Binding(
                    get: { liveSession.activeMode },
                    set: { liveSession.selectMode($0) }
                ),
                micEnabled: Binding(
                    get: { liveSession.micEnabled },
                    set: { liveSession.setMicrophoneEnabled($0) }
                ),
                screenCaptureEnabled: Binding(
                    get: { liveSession.screenCaptureEnabled },
                    set: { liveSession.setScreenCaptureEnabled($0) }
                ),
                isRunning: model.running || liveSession.isRunning,
                spentUSD: liveSession.spentUSD,
                maxUSD: liveSession.maxUSD,
                redactionCount: liveSession.redactionCount,
                onRun: {
                    let trimmed = popover.commandText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, !model.running, !liveSession.isRunning else { return }
                    liveSession.sendCommand(trimmed, mode: liveSession.activeMode)
                    popover.commandText = ""
                },
                onUndo: { liveSession.requestUndo() },
                onStop: {
                    model.stop()
                    liveSession.emergencyStop()
                },
                onOpenMain: {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                },
                onOpenOnboarding: {
                    openWindow(id: "onboarding")
                    NSApp.activate(ignoringOtherApps: true)
                }
            )
            if !liveSession.statusLine.isEmpty {
                Text(liveSession.statusLine)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
            }
            Divider()
            HStack {
                Button("Guide to " + (model.guideApp?.rawValue ?? "reviewed app")) { model.showGuide() }
                    .disabled(model.running || liveSession.isRunning || liveSession.liveEnabled || model.guideApp == nil)
                    .controlSize(.small)
                Spacer()
                Button("Quit Canopy") {
                    model.stop()
                    liveSession.shutdownOnQuit()
                    NSApp.terminate(nil)
                }
                .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
        }
    }
}

@MainActor
final class Workspace: ObservableObject {
    @Published var section: SectionName = CommandLine.arguments.contains("--self-test") ? .notes : .desktop
    @Published var instructions = "Open Calculator"
    @Published var editing = false
    @Published var history = false
    @Published var checking = false
    @Published var workflowSource = ""
    @Published var receipts = [RunReceipt]()
    @Published var archivedReceipts = [RunReceipt]()
    @Published var archiveNotice = ""
    @Published var recordingHistory = false
    @Published var confirmClearHistory = false
    var receiptArchive = ReceiptArchive()
    @Published var progress = ""
    @Published var localExcerpt: String?
    @Published var showExcerpt = false
    @Published var desktopStatus = "Edit a command or record one, then review and run."
    @Published var plannerVisible = false
    @Published var provider = LocalProvider.ollama
    @Published var modelName = ""
    @Published var proposalStatus = ""
    @Published var displayID: CGDirectDisplayID?
    var previousApp: MacApp?
    @Published var command = "Open Atlas"
    @Published var mode = Mode.guide
    @Published var live = false
    @Published var noOp = false
    @Published var selected = "Birch"
    @Published var running = false
    @Published var lastRunWasAgent = false
    @Published var status = "Choose Guide to locate a note without opening it."
    @Published var outcome = "Ready"
    @Published var mascotInspecting = false
    @Published var mascotVoice = MascotExpression.VoiceActivity.idle
    let cursor = CursorOverlay()
    let speech = GuidanceSpeech()
    @Published var spokenGuide = false
    @Published var hindiGuide = false
    private var permit: DispatchPermit?
    var task: Task<Void, Never>?
    private var monitor: NSObjectProtocol?
    private let engine: Coordinator?
    let anchors = ["Atlas": NSView(), "Birch": NSView(), "Harbor": NSView()]

    init() {
        if CommandLine.arguments.contains("--self-test") || CommandLine.arguments.contains("--desktop-test") {
            engine = Coordinator(timeout: .milliseconds(150))
            return
        }
        do {
            let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true).appendingPathComponent("Canopy")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let journal = Journal(url: root.appendingPathComponent("actions.sqlite"))
            let count = try journal.unresolvedCount()
            engine = Coordinator(journal: journal)
            if count > 0 {
                status = "\(count) prior actions may have happened. Inspect the app before retrying."
                outcome = "Review"
            }
        } catch {
            engine = nil
            status = "Can't open the action journal. Runs are disabled."
        }
    }

    func smokeTest() async {
        try? await Task.sleep(for: .milliseconds(400))
        for (kind, expected) in [(Mode.guide,"Guided"), (.preview,"Previewed"), (.assist,"Verified"),
                                 (.assist,"Incomplete"), (.assist,"Cancelled")] {
            mode = kind
            noOp = expected == "Incomplete"
            command = selected == "Birch" ? "Open Atlas" : "Open Birch"
            let key = NSApp.keyWindow
            run()
            try? await Task.sleep(for: .milliseconds(250))
            let panels = NSApp.windows.filter { $0 is NSPanel && $0.isVisible && $0.ignoresMouseEvents }
            guard !panels.isEmpty, NSApp.keyWindow === key else {
                print("Cursor missing or focus changed", outcome, status)
                exit(1)
            }
            if expected == "Cancelled" { stop() }
            await task?.value
            print(outcome, status)
            guard outcome == expected, panels.allSatisfy({ !$0.isVisible }) else { exit(1) }
        }
        print("Canopy demo passed. Accessibility trusted", AXIsProcessTrusted())
        exit(0)
    }

    func stop() {
        speech.stop()
        guard running else { return }
        permit?.cancel()
        task?.cancel()
        cursor.hide()
        outcome = "Stopping"
    }

    func run() {
        guard !running, let engine else { return }
        let grant: ExecutionBroker.Grant?
        let useDesktop = live
        do { grant = useDesktop ? try ExecutionBroker.local(command) : nil }
        catch ExecutionBroker.Failure.busy { status = "Busy"; return }
        catch { status = "Read-only • writer unavailable"; return }
        running = true
        outcome = "Observing"
        status = live ? "Opening the bundled Field Notes fixture…" : "Checking the local note list…"
        let token = DispatchPermit()
        permit = token
        task = Task { [self] in
            defer {
                if let grant { ExecutionBroker.shared?.finish(grant, stopped: Task.isCancelled) }
                if let monitor { NSWorkspace.shared.notificationCenter.removeObserver(monitor) }
                monitor = nil
                cursor.hide()
                permit = nil
                task = nil
                running = false
            }
            do {
                let driver: any WindowDriver
                var completed = false
                defer { if let grant { ExecutionBroker.shared?.returned(grant, verified: completed) } }
                if let grant {
                    guard let broker = ExecutionBroker.shared else { return }
                    try broker.consume(grant, command: "fixture", body: Data(command.utf8))
                    guard AXIsProcessTrusted() else {
                        outcome = "Permission required"
                        status = "Enable Canopy under System Settings → Privacy & Security → Accessibility."
                        return
                    }
                    let url = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("FieldNotes.app")
                    guard FileManager.default.fileExists(atPath: url.path) else {
                        outcome = "Unavailable"
                        status = "Launch the bundled Canopy.app next to FieldNotes.app."
                        return
                    }
                    let app = try await NSWorkspace.shared.openApplication(at: url, configuration: .init())
                    guard app.bundleURL?.standardizedFileURL == url.standardizedFileURL else {
                        throw CocoaError(.fileReadNoPermission)
                    }
                    for _ in 0..<25 where !app.isActive { try await Task.sleep(for: .milliseconds(80)) }
                    try Task.checkCancellation()
                    let pid = app.processIdentifier
                    monitor = NSWorkspace.shared.notificationCenter.addObserver(
                        forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
                    ) { [weak self] note in
                        let front = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                        if front?.processIdentifier != pid {
                            token.cancel()
                            Task { @MainActor in if self?.permit === token { self?.cursor.hide() } }
                        }
                    }
                    driver = try await Task.detached { try AXWindow(pid: pid) }.value
                } else {
                    let targets = anchors.compactMap { name, view -> Target? in
                        guard let window = view.window, let screen = NSScreen.screens.first else { return nil }
                        var rect = window.convertToScreen(view.convert(view.bounds, to: nil))
                        rect.origin.y = screen.frame.maxY - rect.maxY
                        return Target(id: "note." + name.lowercased(), title: name, frame: rect)
                    }
                    driver = Demo(targets: targets, selected: selected, noOp: noOp)
                }
                let result = await engine.run(command: command, mode: mode, driver: driver, permit: token) {
                    [weak self] target in
                    await self?.show(target, token: token)
                }
                if let demo = driver as? Demo { selected = demo.observe().selectedTitle }
                completed = true
                outcome = result.outcome.rawValue.capitalized
                status = result.message
            } catch {
                outcome = token.isCancelled ? "Cancelled" : "Blocked"
                status = token.isCancelled ? "Stopped before dispatch." : error.localizedDescription
            }
        }
    }

    private func show(_ target: Target, token: DispatchPermit) async {
        guard !token.isCancelled else { return }
        outcome = mode == .assist ? "Preparing" : mode.rawValue
        status = "Target · \(target.title)   /   \(target.id)"
        cursor.show(axFrame: target.frame, label: target.title)
        try? await Task.sleep(for: .milliseconds(1300))
    }
}

struct Anchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

struct ControlRoom: View {
    @ObservedObject var model: Workspace
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Label("Canopy", systemImage: "leaf.fill").font(.title.bold()).foregroundStyle(.green)
                Spacer()
                Text("ALPHA   /   OFFLINE").font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 14) {
                Picker("Target", selection: $model.live) {
                    Text("Local demo").tag(false)
                    Text("Field Notes app").tag(true)
                }.pickerStyle(.segmented)
                if model.live {
                    Text("Canopy brings Field Notes forward. Switching apps cancels the request. Use the leaf menu to stop.")
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    HStack {
                        ForEach(["Atlas","Birch","Harbor"], id: \.self) { name in
                            VStack(spacing: 8) {
                                Image(systemName: model.selected == name ? "doc.text.fill" : "doc")
                                Text(name).font(.headline)
                                Text(model.selected == name ? "Selected" : "Note").font(.caption)
                            }
                            .frame(maxWidth: .infinity).padding(.vertical, 18)
                            .background(model.selected == name ? Color.green.opacity(0.15) : Color.secondary.opacity(0.08),
                                        in: RoundedRectangle(cornerRadius: 12))
                            .background(Anchor(view: model.anchors[name]!))
                        }
                    }
                    Toggle("Simulate an action with no effect", isOn: $model.noOp)
                }
                Picker("Mode", selection: $model.mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                TextField("Open Atlas", text: $model.command).textFieldStyle(.roundedBorder).controlSize(.large)
                    .onSubmit { model.run() }
                Text("Open Atlas   ·   Open Birch   ·   Open Harbor").font(.caption).foregroundStyle(.secondary)
            }.disabled(model.running)
            HStack {
                Button("Run", action: model.run).buttonStyle(.borderedProminent).disabled(model.running)
                Button("Stop", role: .destructive, action: model.stop).disabled(!model.running).keyboardShortcut(.cancelAction)
                Spacer()
                Text(model.outcome).font(.headline)
            }.controlSize(.large)
            Text(model.status).font(.callout).textSelection(.enabled)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .topLeading)
        }.padding(26).frame(width: 510)
    }
}
