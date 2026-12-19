import CanopyEngine
import AppKit
import SwiftUI
import CanopyCore
import CanopyCursor
import CanopyDesktop
import CanopyBrowser
import CanopyCamera
import CanopyPoster

// Fixed regression scenarios only. This executable is never bundled in Canopy.app.
@main
struct CanopySmoke: App {
    @StateObject private var model = Workspace()

    var body: some Scene {
        Window("Canopy smoke test", id: "fixtures") {
            VStack {
                switch model.section {
                case .desktop: Text(model.desktopStatus)
                case .browser: BrowserView()
                case .camera: HandGameView()
                case .poster: PosterView()
                case .notes:
                    HStack {
                        ForEach(["Atlas", "Birch", "Harbor"], id: \.self) { name in
                            Text(name).padding().background(Anchor(view: model.anchors[name]!))
                        }
                    }
                }
            }
            .frame(width: 540, height: 480)
            .onAppear { NSApp.activate(ignoringOtherApps: true) }
            .onDisappear { model.stop() }
            .task {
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
                print("Choose a smoke test flag.")
                exit(2)
            }
        }
    }
}

enum SectionName: String, CaseIterable {
    case desktop = "Desktop", browser = "Web", camera = "Hand game", poster = "Poster", notes = "Field Notes"
}

@MainActor
final class Workspace: ObservableObject {
    @Published var section: SectionName = CommandLine.arguments.contains("--self-test") ? .notes : .desktop
    var instructions = "Open Calculator"
    var receipts = [RunReceipt]()
    var recordingHistory = false
    var receiptArchive = ReceiptArchive()
    var progress = ""
    var localExcerpt: String?
    @Published var desktopStatus = "Preparing fixture…"
    var plannerVisible = false
    var provider = LocalProvider.ollama
    var modelName = ""
    var proposalStatus = ""
    var displayID: CGDirectDisplayID?
    var previousApp: MacApp?
    var command = "Open Atlas"
    var mode = Mode.guide
    var noOp = false
    var selected = "Birch"
    var running = false
    var status = ""
    var outcome = "Ready"
    let cursor = CursorOverlay()
    private var permit: DispatchPermit?
    var task: Task<Void, Never>?
    private let engine = Coordinator(timeout: .milliseconds(150))
    let anchors = ["Atlas": NSView(), "Birch": NSView(), "Harbor": NSView()]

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
        guard running else { return }
        permit?.cancel()
        task?.cancel()
        cursor.hide()
        outcome = "Stopping"
    }

    private func run() {
        guard !running else { return }
        running = true
        outcome = "Observing"
        let token = DispatchPermit()
        permit = token
        task = Task { [self] in
            defer {
                cursor.hide()
                permit = nil
                task = nil
                running = false
            }
            let targets = anchors.compactMap { name, view -> Target? in
                guard let window = view.window, let screen = NSScreen.screens.first else { return nil }
                var rect = window.convertToScreen(view.convert(view.bounds, to: nil))
                rect.origin.y = screen.frame.maxY - rect.maxY
                return Target(id: "note." + name.lowercased(), title: name, frame: rect)
            }
            let demo = Demo(targets: targets, selected: selected, noOp: noOp)
            let result = await engine.run(command: command, mode: mode, driver: demo, permit: token) {
                [weak self] target in
                await self?.show(target, token: token)
            }
            selected = demo.observe().selectedTitle
            outcome = result.outcome.rawValue.capitalized
            status = result.message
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
