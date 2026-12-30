import AppKit
import CanopyBrainClient
import CanopySpeech
import SwiftUI

// Decide before constructing the SwiftUI delegate or starting any desktop services.
@main
enum CanopyEntry {
    @MainActor static func main() {
        guard !CanopyInstallLocation.requiresMove(Bundle.main.bundleURL) else {
            let app = NSApplication.shared
            _ = app.setActivationPolicy(.regular)
            app.activate()
            let alert = NSAlert()
            alert.messageText = "Move Canopy to Applications"
            alert.informativeText = "Copy Canopy to Applications or your Applications folder, then open it from there."
            alert.addButton(withTitle: "Quit")
            alert.runModal()
            exit(0)
        }
        if let status = InstalledModelTrial.launch(arguments: CommandLine.arguments, bundle: .main) {
            exit(status)
        }
        CanopyApp.main()
    }
}

struct CanopyApp: App {
    @NSApplicationDelegateAdaptor(CanopyAppDelegate.self) private var delegate

    init() {
        if CommandLine.arguments.contains("--mascot-render-test") {
            exit(CanopyMascot.renderSmokeTest() ? 0 : 1)
        }
    }

    var body: some Scene {
        // Keep launch free of restorable window scenes, including Settings.
        MenuBarExtra("Canopy", systemImage: "leaf.fill") {
            MenuBarHost(draft: delegate.liveSession.draft, liveSession: delegate.liveSession,
                        choice: delegate.liveSession.voiceChoice, reviewed: delegate.liveSession.reviewedVoice, assistant: delegate.assistant,
                        shortcut: delegate.shortcut, openWorkspace: delegate.openWorkspace,
                        openHistory: delegate.openHistory, openAnnotations: delegate.openAnnotations,
                        openSettings: delegate.openSettings)
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…", action: delegate.openSettings)
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Button("Show Canopy", action: delegate.showAssistant)
                Button("Open Command Panel", action: delegate.openCommandPanel)
                Button("Open Workspace", action: delegate.openWorkspace)
                Button("Open Annotations", action: delegate.openAnnotations)
                Button("Show Introduction", action: delegate.openSetup)
                Button("Activity Details", action: delegate.openTelemetry)
            }
        }
    }
}

@MainActor
private final class MenuBarPresentation: ObservableObject {
    @Published var showingDiagnostics = false
}

private struct MenuBarHost: View {
    @ObservedObject var draft: GoalDraft
    @ObservedObject var liveSession: LiveSessionController
    @ObservedObject var choice: VoiceChoice
    @ObservedObject var reviewed: VoiceSession
    @ObservedObject var assistant: AssistantPanelController
    @ObservedObject var shortcut: AssistantShortcutController
    var openWorkspace: () -> Void
    var openHistory: () -> Void
    var openAnnotations: () -> Void
    var openSettings: () -> Void
    @StateObject private var presentation = MenuBarPresentation()

    private var microphoneControls: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle("Live microphone", isOn: Binding(
                    get: { liveSession.micEnabled },
                    set: { liveSession.setMicrophoneEnabled($0) }
                ))
                Spacer()
                Button("Set up voice…") {
                    liveSession.requestVoiceSettings()
                    openSettings()
                }
                .controlSize(.small)
            }
            Group {
                if liveSession.voiceHandoff != nil {
                    Text("Reconnecting microphone…")
                } else if liveSession.hudControlsOnly {
                    Text(HUDPresentation.controlsOnlyInstructions)
                } else if let route = liveSession.confirmedVoice {
                    Text("Listening · \(route.modelTitle)")
                    Text("Say “Canopy” before each request. Say “Stop” to stop the task. Use the mic button to stop listening.")
                } else if liveSession.micEnabled {
                    Text("Starting live voice… Waiting for confirmation. Microphone off.")
                } else {
                    if reviewed.isActive {
                        Button("Stop reviewed input") { reviewed.stop() }
                    }
                    if let issue = liveSession.voiceStartIssue {
                        Text(issue.message)
                        if let page = issue.settings, page != .voice {
                            Button("Open \(page.rawValue) settings…") {
                                liveSession.requestedSettingsPage = page
                                liveSession.voiceStartFailure = nil
                                openSettings()
                            }
                        }
                    } else if choice.selection.provider == .apple {
                        Text("Apple Speech makes drafts only. Set up Whisper for live listening.")
                    } else if choice.selection.provider != .whisper || choice.lease == nil {
                        Text(VoiceStartIssue.whisper.message)
                    } else {
                        Text(choice.selectionLabel)
                    }
                    Text("Live sends “Canopy…” requests directly. The panel mic makes a draft to review.")
                        .foregroundStyle(.secondary)
                }
                if liveSession.needsVoicePlanner {
                    Text("Choose a model for answers and planned tasks. Whisper only turns speech into text.")
                }
            }
            .font(.caption)
            .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 4)
    }

    var body: some View {
        let status = liveSession.hudPresentation()
        VStack(spacing: 0) {
            Label(status.accessibilityValue, systemImage: status.icon)
                .font(.callout.weight(.medium))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
            ConnectedMenuBar(
                session: liveSession,
                openPip: { assistant.activate() },
                openHistory: openHistory,
                openSettings: openSettings
            )
            Button("Open Annotations", action: openAnnotations)
                .padding(.bottom, 6)
            microphoneControls
            Toggle("Share window", isOn: Binding(
                get: { liveSession.screenCaptureEnabled },
                set: { liveSession.setScreenCaptureEnabled($0) }
            ))
            .padding(.horizontal, 14)
            PlannerModelPicker(session: liveSession)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 6)
            if !draft.notice.isEmpty {
                Text(verbatim: draft.notice)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 14)
            }
            Divider()
            HStack {
                Button("Command Panel") { assistant.showExpanded() }
                Button("Show Canopy") { assistant.activate() }
                if assistant.isVisible {
                    Button(liveSession.pipHideStopsWork ? "Hide and stop" : "Hide Canopy") { assistant.hide() }
                }
                Spacer()
                Button("Settings…", action: openSettings)
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            HStack {
                Menu("Shortcut") {
                    Toggle("Hold to talk and review", isOn: Binding(
                        get: { shortcut.holdEnabled }, set: { shortcut.setHoldEnabled($0) }
                    ))
                    Divider()
                    Picker("Global assistant shortcut", selection: Binding(
                        get: { shortcut.preferred }, set: { shortcut.select($0) }
                    )) {
                        ForEach(AssistantShortcut.allCases, id: \.self) {
                            Text($0.title).tag($0)
                        }
                    }
                }
                .help(shortcut.status)
                Text(shortcut.status)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Quit Canopy") { NSApp.terminate(nil) }
            }
            .controlSize(.small)
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
        .sheet(isPresented: $presentation.showingDiagnostics) {
            CanopyDiagnosticsView(liveSession: liveSession)
        }
    }
}
