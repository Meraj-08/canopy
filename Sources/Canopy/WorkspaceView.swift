import CanopyBrainClient
import CanopyCore
import CanopySpeech
import SwiftUI

/// Shared by the editor and the review sheet. No mode, grant or submit callback.
@MainActor
final class GoalDraft: ObservableObject {
    @Published var history = false
    @Published var prompts = false
    @Published var claudeExternalAgent = false
    @Published var voice = MascotExpression.VoiceActivity.idle
    @Published var text = ""
    @Published var notice = ""

    func load(_ source: String) {
        text = source
        notice = "Review the goal and mode before submitting. Nothing has been sent."
    }

    func openURL(_: URL) {
        // Even if Launch Services delivers a stale registration, never interpret
        // the URL as a command, a prompt, a mode change or a window identifier.
        notice = "Canopy doesn’t accept commands from links."
    }
}

struct WorkspaceView: View {
    @ObservedObject var liveSession: LiveSessionController
    @StateObject private var draft = GoalDraft()

    private func submitGoal() {
        guard !liveSession.isRunning,
              !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        draft.notice = ""
        liveSession.sendCommand(draft.text, mode: liveSession.activeMode)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                CanopyMascot(expression: MascotExpression(
                    voice: liveSession.micEnabled && !liveSession.isRunning ? .listening : draft.voice,
                    isSpeaking: false, isRunning: liveSession.isRunning, taskOutcome: liveSession.statusLine
                ))
                Text("Canopy").font(.title.bold())
                Spacer()
                Button("Saved prompts…") { draft.prompts = true }
                    .disabled(liveSession.isRunning)
                    .sheet(isPresented: $draft.prompts) { RoutineLibraryView(draft: draft) }
                Button("Claude Code…") { draft.claudeExternalAgent = true }
                    .sheet(isPresented: $draft.claudeExternalAgent) {
                        ClaudeExternalAgentView(
                            liveSession: liveSession,
                            controller: liveSession.claudeExternalAgent,
                            draftGoal: draft.text
                        )
                    }
                Button("History…") { draft.history = true }
                    .sheet(isPresented: $draft.history) { RunDetails() }
            }
            Text("Describe a goal").font(.headline)
            TextEditor(text: $draft.text)
                .font(.body)
                .autocorrectionDisabled()
                .frame(height: 100)
                .padding(6)
                .overlay(RoundedRectangle(cornerRadius: 8).stroke(.secondary.opacity(0.4)))
                .accessibilityLabel("Describe a goal")
                .disabled(liveSession.isRunning)
            if !draft.notice.isEmpty {
                Text(draft.notice).font(.callout).foregroundStyle(.secondary)
            }
            if !liveSession.isRunning && !liveSession.liveEnabled {
                VoiceControls(onActivityChange: { activity in
                    draft.voice = switch activity {
                    case .idle: .idle
                    case .preparing: .preparing
                    case .listening: .listening
                    case .transcribing: .transcribing
                    case .readyForReview: .readyForReview
                    case .blocked: .blocked
                    case .cancelled: .cancelled
                    }
                }) { command in
                    draft.load(command)
                }
            }
            PlannerModelPicker(session: liveSession)
            HStack {
                Picker("Mode", selection: Binding(
                    get: { liveSession.activeMode },
                    set: { liveSession.selectMode($0) }
                )) {
                    Text("Dry run").tag(BrainExecutionMode.dryRun)
                    Text("Guide").tag(BrainExecutionMode.guide)
                    Text("Background").tag(BrainExecutionMode.background)
                    Text("Drive").tag(BrainExecutionMode.drive)
                }.disabled(liveSession.isRunning || liveSession.liveEnabled)
                Button(liveSession.activeMode == .dryRun || liveSession.activeMode == .guide
                       ? "Preview goal" : "Run goal", action: submitGoal)
                    .buttonStyle(.borderedProminent)
                    .disabled(liveSession.isRunning || draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Send the request and current app context to your configured agent in the selected mode.")
                Button("Stop", role: .destructive) { liveSession.emergencyStop(reason: "Stopped") }
                    .keyboardShortcut(.cancelAction)
                    .disabled(!liveSession.isRunning && !liveSession.liveEnabled)
            }
            Divider()
            ScrollView {
                Text(liveSession.statusLine).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 76)
        }
        .padding(20).frame(width: 570)
        .onOpenURL { draft.openURL($0) }
        .onChange(of: liveSession.isRunning) { _, running in
            if running { draft.prompts = false; draft.history = false }
        }
    }
}
