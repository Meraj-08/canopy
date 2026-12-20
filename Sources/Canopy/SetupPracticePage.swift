import AppKit
import CanopyBrainClient
import SwiftUI

/// A local Dry Run preview and the existing disposable-note milestones.
/// Preflight stays behind a disclosure and runs only when Recheck is pressed.
@MainActor
public struct SetupPracticePage: View {
    @ObservedObject public var model: FirstRunSetupModel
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
            preview
            target(practice)
            milestones(practice)
            feedback(practice)
            if let summary = practice.writtenReadinessSummary {
                Text(summary)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityLabel("Written readiness summary")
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
                }))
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
                    : "Simulation only. The practice milestones below are unchanged.")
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
        SetupRowCard {
            VStack(alignment: .leading, spacing: 4) {
                Text(practice.connectionKind.badgeLabel)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(practice.connectionKind.isLiveConnection ? Color.green : Color.secondary)
                Text(practice.targetName)
                    .font(.caption.monospaced())
                Text(practice.currentContent)
                    .font(.callout)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
                    .accessibilityLabel("Practice note")
                    .accessibilityValue(practice.currentContent)
            }
        }
    }

    private func milestones(_ practice: DisposablePracticeState) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            milestone("Practice Guide", done: practice.practicedGuide, hint: "Highlights the practice note in this window and does not change it.") {
                model.practiceGuideOnDisposableTarget()
            }
            Text(model.inputPreferences.inputAuthorityOptIn
                ? "Drive opt-in is on in Advanced settings. Practice control below does not change it."
                : "Drive opt-in is off in Advanced settings. Practice control below does not change it.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            milestone("Allow practice control", done: practice.driveGrantedSeparately, hint: "Lets this window edit the practice note. Does not switch Drive input authority on or off, and does not prompt macOS.") {
                model.grantDriveSeparatelyForPractice()
            }
            milestone("Apply practice edit", done: practice.appliedChange, enabled: practice.driveGrantedSeparately, hint: "Replaces the practice note in this window. It does not type into another app.") {
                model.beginAndApplyDisposableChange()
            }
            HStack(spacing: 8) {
                Button("Stop") {
                    model.triggerStopInterruptDuringPractice()
                }
                .keyboardShortcut(".", modifiers: [.command])
                .tint(.red)
                .accessibilityHint("Stops the practice step and revokes execution authority. Command-period also does this.")
                milestone("Verify note", done: practice.verifiedChange, enabled: practice.appliedChange || practice.triggeredStopInterrupt, hint: "Compares the practice note with what the milestones did. It does not approve other apps.") {
                    model.verifyDisposableChange()
                }
                milestone("Undo", done: practice.triedSupportedUndo, enabled: practice.canTrySupportedUndo, hint: "Restores the original practice note when an edit can be inverted.") {
                    model.trySupportedUndoOnDisposableTarget()
                }
            }
            HStack(spacing: 8) {
                Button("Write summary") {
                    model.generateWrittenReadinessSummary()
                }
                .accessibilityHint("Writes the current connection, routes, and milestone flags. It does not grant access.")
                Button("Reset practice note") {
                    model.resetPractice()
                }
                .accessibilityHint("Restores the original note in this window and revokes practice authority.")
            }
        }
    }

    private func milestone(
        _ title: String,
        done: Bool,
        enabled: Bool = true,
        hint: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: done ? "checkmark.circle.fill" : "circle")
        }
        .disabled(!enabled)
        .accessibilityHint(hint)
        .accessibilityValue(done ? "Done" : "Not done")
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
                        .foregroundStyle(report.hasBlockers ? Color.orange : Color.green)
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
                                .foregroundStyle(.orange)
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
        case .warning: .orange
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
