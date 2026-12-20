import CanopyBrainClient
import SwiftUI

/// Native menu-bar popover for fast voice/text commands, mode switching, live spend metering, and instant stop.
public struct MenuBarPopoverView: View {
    @Binding public var commandText: String
    @Binding public var executionMode: BrainExecutionMode
    @Binding public var micEnabled: Bool
    @Binding public var screenCaptureEnabled: Bool
    public let isRunning: Bool
    public let canSubmit: Bool
    public let canUndo: Bool
    public let spentUSD: Double
    public let maxUSD: Double
    public let redactionCount: Int
    public let onRun: () -> Void
    public let onUndo: () -> Void
    public let onStop: () -> Void
    public let onOpenMain: () -> Void
    public let onOpenOnboarding: () -> Void

    public init(
        commandText: Binding<String>,
        executionMode: Binding<BrainExecutionMode>,
        micEnabled: Binding<Bool>,
        screenCaptureEnabled: Binding<Bool>,
        isRunning: Bool,
        canSubmit: Bool = true,
        canUndo: Bool = false,
        spentUSD: Double = 0.0,
        maxUSD: Double = 2.0,
        redactionCount: Int = 0,
        onRun: @escaping () -> Void,
        onUndo: @escaping () -> Void,
        onStop: @escaping () -> Void,
        onOpenMain: @escaping () -> Void,
        onOpenOnboarding: @escaping () -> Void
    ) {
        self._commandText = commandText
        self._executionMode = executionMode
        self._micEnabled = micEnabled
        self._screenCaptureEnabled = screenCaptureEnabled
        self.isRunning = isRunning
        self.canSubmit = canSubmit
        self.canUndo = canUndo
        self.spentUSD = spentUSD
        self.maxUSD = maxUSD
        self.redactionCount = redactionCount
        self.onRun = onRun
        self.onUndo = onUndo
        self.onStop = onStop
        self.onOpenMain = onOpenMain
        self.onOpenOnboarding = onOpenOnboarding
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Canopy", systemImage: "leaf.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                Spacer()
                Text(String(format: "$%.3f / $%.2f", spentUSD, maxUSD))
                    .font(.caption2.monospacedDigit())
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15), in: Capsule())
            }

            Picker("Mode", selection: $executionMode) {
                Text("Dry run").tag(BrainExecutionMode.dryRun)
                Text("Guide").tag(BrainExecutionMode.guide)
                Text("Background").tag(BrainExecutionMode.background)
                Text("Drive").tag(BrainExecutionMode.drive)
            }
            .pickerStyle(.segmented)
            .disabled(isRunning || micEnabled || screenCaptureEnabled)

            HStack(spacing: 6) {
                TextField("Ask in English, Hindi, or Hinglish…", text: $commandText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(onRun)
                Button(executionMode == .dryRun || executionMode == .guide ? "Preview" : "Run goal", action: onRun)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSubmit || commandText.trimmingCharacters(in: .whitespaces).isEmpty || isRunning)
            }

            HStack {
                Toggle("Voice (Mic)", isOn: $micEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(isRunning && !micEnabled)
                Toggle("Share Window", isOn: $screenCaptureEnabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .disabled(isRunning && !screenCaptureEnabled)
                Spacer()
                if redactionCount > 0 {
                    Label("\(redactionCount) scrubbed", systemImage: "eye.slash.fill")
                        .font(.caption2)
                        .foregroundStyle(.teal)
                }
            }

            HStack(spacing: 8) {
                Button("Undo", action: onUndo)
                    .controlSize(.small)
                    .disabled(isRunning || !canUndo)
                Button("Setup", action: onOpenOnboarding)
                    .controlSize(.small)
                Button("Workspace", action: onOpenMain)
                    .controlSize(.small)
                Spacer()
                Button("Stop (Esc×2)", role: .destructive, action: onStop)
                    .buttonStyle(.borderedProminent)
                    .tint(.red)
                    .controlSize(.small)
                    .disabled(!isRunning && !micEnabled && !screenCaptureEnabled)
            }
        }
        .padding(14)
        .frame(width: 340)
    }
}
