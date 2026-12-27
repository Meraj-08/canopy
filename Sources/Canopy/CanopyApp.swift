import AppKit
import CanopyBrainClient
import CanopySpeech
import SwiftUI

// Decide before constructing the SwiftUI delegate or starting any desktop services.
@main
enum CanopyEntry {
    @MainActor static func main() {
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
                        openSetup: delegate.openSetup, openSettings: delegate.openSettings)
        }
        .menuBarExtraStyle(.window)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…", action: delegate.openSettings)
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .newItem) {
                Button("Show Assistant", action: delegate.showAssistant)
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
    @Published var choosingVoice = false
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
    var openSetup: () -> Void
    var openSettings: () -> Void
    @StateObject private var presentation = MenuBarPresentation()

    var body: some View {
        VStack(spacing: 0) {
            ConnectedMenuBar(
                session: liveSession,
                openPip: { assistant.showExpanded() },
                openHistory: openHistory,
                openSettings: openSettings
            )
            Button("Open Annotations", action: openAnnotations)
                .padding(.bottom, 6)
            Toggle("Live microphone", isOn: Binding(
                get: { liveSession.micEnabled },
                set: { liveSession.setMicrophoneEnabled($0) }
            ))
            .padding(.horizontal, 14)
            Text("The mic stays on between requests. Say “Canopy” before each request or “Stop” to end listening.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
            Toggle("Share window", isOn: Binding(
                get: { liveSession.screenCaptureEnabled },
                set: { liveSession.setScreenCaptureEnabled($0) }
            ))
            .padding(.horizontal, 14)
            if presentation.choosingVoice {
                VoiceOptions(choice: liveSession.voiceChoice, compact: true, continuous: true) {
                    presentation.choosingVoice = false
                }.padding(.horizontal, 14)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(choice.selectionLabel)
                if let route = liveSession.confirmedVoice {
                    Text("Listening · Confirmed local \(route.modelTitle) · \(VoiceRoute.revision.prefix(8)) · \(route.language)")
                } else if liveSession.micEnabled {
                    Text("Waiting for Brain confirmation · Microphone off")
                } else if reviewed.isActive {
                    Button("Stop reviewed input") { reviewed.stop() }
                }
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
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
            } else if !liveSession.statusLine.isEmpty {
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
                Button("Command Panel") { assistant.showExpanded() }
                Button("Show Assistant") { assistant.showCompact() }
                if assistant.isVisible {
                    Button("Hide Assistant") { assistant.hide() }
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
