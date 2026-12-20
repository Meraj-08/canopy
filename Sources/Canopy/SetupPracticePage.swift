import AppKit
import CanopyBrainClient
import SwiftUI

/// A local Dry Run preview and the existing disposable-note milestones.
/// Preflight stays behind a disclosure and runs only when Recheck is pressed.
@MainActor
public struct SetupPracticePage: View {
    @ObservedObject public var model: FirstRunSetupModel
    @Environment(\.colorScheme) private var scheme
    private var blue: Color { .canopySetupBlue(scheme) }
    private let openSettings: (URL) -> Void

    public init(
        model: FirstRunSetupModel,
        openSettings: @escaping (URL) -> Void = { url in
            _ = NSWorkspace.shared.open(url)
        }
    ) {
        self.model = model
        self.openSettings = openSettings
    }

    public var body: some View {
        let practice = model.practiceState
        VStack(alignment: .leading, spacing: 10) {
            target(practice)
            DisclosureGroup("Preview a request locally") {
                preview.padding(.top, 6)
            }
            DisclosureGroup("Practice history and summary") {
                VStack(alignment: .leading, spacing: 8) {
                    feedback(practice)
                    Button("Write summary") { model.generateWrittenReadinessSummary() }
                    if let summary = practice.writtenReadinessSummary {
                        Text(summary).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }.padding(.top, 6)
            }
            DisclosureGroup {
                preflight
            } label: {
                Text("Preflight and troubleshooting")
                    .font(.callout.weight(.semibold))
            }
            .accessibilityHint("Shows nonmutating checks. Opening it does not run them or change the Mac.")
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                TextField("Local preview", text: Binding(get: {
                    model.dryRunPrompt
                }, set: { value in
                    model.dryRunPrompt = value
                }), axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Local preview prompt")
                .accessibilityHint("Used only for a simulated plan. It does not click or type in another app.")
                Button("Preview locally") {
                    model.runLocalDryRun()
                }
                .accessibilityHint("Runs a local Dry Run. Nothing is granted, sent, or clicked.")
            }
            if let result = model.lastDryRunResult {
                Text(result.connectionBadgeText)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(result.simulatedPlanSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text(result.isLiveConnection || result.grantedLiveAuthority
                    ? "This result reports a live effect. Read it before continuing."
                    : "Simulation only. The practice note is unchanged.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Optional. The preview stays in this window and does not mark a milestone done.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func target(_ practice: DisposablePracticeState) -> some View {
        let step = PracticeStep(practice)
        let blocked = !step.canPerform(model)
        return SetupRowCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Sample note", systemImage: "note.text").font(.headline)
                    Spacer()
                    Text(practice.connectionKind.isLiveConnection ? practice.connectionKind.badgeLabel : "Local simulation")
                        .font(.callout).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(practice.currentContent)
                    if step == .edit {
                        Label(practice.proposedContent, systemImage: "arrow.turn.down.right")
                            .foregroundStyle(blue)
                            .accessibilityLabel("Proposed text, \(practice.proposedContent)")
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(blue.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
                .overlay {
                    if step == .consent || step == .edit {
                        RoundedRectangle(cornerRadius: 8).stroke(blue, lineWidth: 1.5)
                    }
                }
                Text(blocked ? "Practice needs a simulation. Reopen Setup to start a new sample." : step.instruction)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.updatesFrequently)
                HStack {
                    if step != .stop {
                        Button(step.action) { step.perform(model) }
                            .buttonStyle(.bordered)
                            .tint(blue)
                            .disabled(blocked)
                    }
                    if step == .stop || step == .edit {
                        Button("Stop", role: .destructive) { model.triggerStopInterruptDuringPractice() }
                            .keyboardShortcut(".", modifiers: [.command])
                            .accessibilityHint("Stop practice with Command-period.")
                    }
                    Spacer()
                    Text(step.progress).font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                }
            }.padding(.vertical, 4)
        }
    }

    private func feedback(_ practice: DisposablePracticeState) -> some View {
        let lines = SetupPracticeFeedback.lines(practice, driveOptIn: model.inputPreferences.inputAuthorityOptIn)
        return VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let start = max(0, practice.eventLog.count - 3)
            ForEach(start..<practice.eventLog.count, id: \.self) { index in
                Text(practice.eventLog[index])
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Practice feedback")
        .accessibilityValue(lines.joined(separator: " "))
        .accessibilityAddTraits(.updatesFrequently)
    }

    private var preflight: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recheck reads the helper, permissions, broker, apps, and routes. It does not grant access, send a payload, or change another app. If a permission resets after a rebuild, re-sign Canopy and recheck.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Toggle(isOn: Binding(get: {
                model.consentedToTestPayloadNetworkCost
            }, set: { value in
                model.consentedToTestPayloadNetworkCost = value
            })) {
                Text("Allow a later harmless remote test to count network cost")
            }
            .font(.callout)
            .accessibilityHint("Stores the choice for the next recheck. Recheck still does not send the payload.")
            HStack {
                Button("Recheck") {
                    model.runPreflightChecks()
                }
                .accessibilityHint("Runs the nonmutating preflight again.")
                if let report = model.preflightReport {
                    Text(report.summaryLine)
                        .font(.caption.monospaced())
                        .foregroundStyle(report.hasBlockers ? Color.red : Color.green)
                } else {
                    Text("Not run yet")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if let report = model.preflightReport {
                ForEach(report.items) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Image(systemName: icon(item.status))
                                .foregroundStyle(color(item.status))
                                .accessibilityHidden(true)
                            Text(item.title)
                                .font(.callout.weight(.semibold))
                            Spacer()
                            Text(label(item.status))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(color(item.status))
                        }
                        Text(item.detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let fix = item.actionableFix {
                            Text(fix)
                                .font(.caption)
                                .foregroundStyle(blue)
                        }
                        if let permission = item.systemSettingsPermission {
                            Button("Open Settings") {
                                openSettings(permission.systemSettingsURL)
                            }
                            .controlSize(.small)
                            .accessibilityHint("Opens Privacy & Security for \(permission.rawValue).")
                        }
                    }
                    .accessibilityElement(children: .contain)
                }
            }
        }
        .padding(.top, 6)
    }

    private func icon(_ status: PreflightItemStatus) -> String {
        switch status {
        case .passed: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .blocked: "xmark.octagon.fill"
        }
    }

    private func color(_ status: PreflightItemStatus) -> Color {
        switch status {
        case .passed: .green
        case .warning: blue
        case .blocked: .red
        }
    }

    private func label(_ status: PreflightItemStatus) -> String {
        switch status {
        case .passed: "Passed"
        case .warning: "Warning"
        case .blocked: "Blocked"
        }
    }
}

enum PracticeStep: Int {
    case guide = 1, consent, edit, stop, verify, undo, complete, interrupted

    init(_ state: DisposablePracticeState) {
        if state.triggeredStopInterrupt && !state.appliedChange { self = .interrupted }
        else if !state.practicedGuide { self = .guide }
        else if !state.driveGrantedSeparately { self = .consent }
        else if !state.appliedChange { self = .edit }
        else if !state.triggeredStopInterrupt { self = .stop }
        else if !state.verifiedChange { self = .verify }
        else if state.canTrySupportedUndo { self = .undo }
        else { self = .complete }
    }

    var progress: String {
        switch self {
        case .complete: "Complete"
        case .interrupted: "Stopped"
        default: "Step \(rawValue) of 6"
        }
    }

    // The step names the next action. Pip reflects what has actually happened.
    var heroStep: Int {
        switch self {
        case .guide: 0
        case .consent: 1
        case .edit: 2
        case .stop: 3
        case .verify, .interrupted: 4
        case .undo: 5
        case .complete: 6
        }
    }

    var instruction: String {
        switch self {
        case .guide: "Ask Pip to point out the note without editing it."
        case .consent: "Pip highlighted the note. Allow control of just this sample to preview an edit."
        case .edit: "The second line is a preview. Apply it here or stop without changing the note."
        case .stop: "Pip edited the sample. Press Stop to end practice control."
        case .verify: "Control stopped. Check the note against the preview."
        case .undo: "The note matches the preview. Undo to bring back the original."
        case .complete: "Pip restored the original note. Your apps stayed untouched."
        case .interrupted: "You stopped before the edit. The note stayed the same."
        }
    }

    var action: String {
        switch self {
        case .guide: "Highlight note"
        case .consent: "Allow practice control"
        case .edit: "Apply practice edit"
        case .stop: "Stop"
        case .verify: "Verify note"
        case .undo: "Undo"
        case .complete, .interrupted: "Practice again"
        }
    }

    @MainActor func canPerform(_ model: FirstRunSetupModel) -> Bool {
        guard self == PracticeStep(model.practiceState) else { return false }
        // The shared practice API can admit live authority with a verified
        // connection. Setup only offers the simulated path, even after a route change.
        switch self {
        case .guide, .consent, .edit:
            return !model.handshakeState.isVerified && !model.practiceState.connectionKind.isLiveConnection
        default: return true
        }
    }

    @MainActor func perform(_ model: FirstRunSetupModel) {
        guard canPerform(model) else { return }
        switch self {
        case .guide: model.practiceGuideOnDisposableTarget()
        case .consent: model.grantDriveSeparatelyForPractice()
        case .edit: model.beginAndApplyDisposableChange()
        case .stop: model.triggerStopInterruptDuringPractice()
        case .verify: model.verifyDisposableChange()
        case .undo: model.trySupportedUndoOnDisposableTarget()
        case .complete, .interrupted: model.resetPractice()
        }
    }
}
