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
    public let recipientDisclosure: MenuBarRecipientDisclosure
    public let onOpenDiagnostics: (() -> Void)?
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
        recipientDisclosure: MenuBarRecipientDisclosure = .unavailable,
        onOpenDiagnostics: (() -> Void)? = nil,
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
        self.recipientDisclosure = recipientDisclosure
        self.onOpenDiagnostics = onOpenDiagnostics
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
                Text("Preview").tag(BrainExecutionMode.dryRun)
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
                Toggle("Continuous listening", isOn: $micEnabled)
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

            RecipientDisclosureCard(
                disclosure: recipientDisclosure,
                onOpenDiagnostics: onOpenDiagnostics
            )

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

private struct RecipientDisclosureCard: View {
    let disclosure: MenuBarRecipientDisclosure
    let onOpenDiagnostics: (() -> Void)?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: iconName)
                    .font(.caption2)
                    .foregroundStyle(accentColor)
                Text(disclosure.headline)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(disclosure.tone == .caution ? .primary : .secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                if let onOpenDiagnostics {
                    Button("Diagnostics…", action: onOpenDiagnostics)
                        .font(.caption2)
                        .buttonStyle(.link)
                        .accessibilityLabel("Open Diagnostics and data recipients")
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                disclosureRow("Planner", value: disclosure.plannerLabel)
                if let fallbackLabel = disclosure.fallbackLabel {
                    Text(fallbackLabel)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                disclosureRow("Voice", value: disclosure.voiceLabel)
                disclosureRow("Window", value: disclosure.windowLabel)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(disclosure.accessibilitySummary)

            if let footnote = disclosure.footnote {
                Text(footnote)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
    }

    private func disclosureRow(_ label: String, value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Text("\(label):")
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.caption2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var iconName: String {
        switch disclosure.tone {
        case .neutral: "info.circle"
        case .local: "lock.shield"
        case .active: "arrow.up.right.circle"
        case .caution: "exclamationmark.triangle"
        }
    }

    private var accentColor: Color {
        switch disclosure.tone {
        case .neutral: .secondary
        case .local: .green
        case .active: .blue
        case .caution: .orange
        }
    }
}
