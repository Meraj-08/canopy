import CanopyBrainClient
import SwiftUI

extension LiveSessionController {
    var windowSharingStatus: String {
        guard taskStarted, !plannerLocalOnly, !localPlannerConnected, !external,
              let active = connectedProviders.first else { return "Off" }
        let text = taskSharing.allows(.text, providerSpec: active)
        let pictures = screenCaptureEnabled && picturesAllowed
        guard text || pictures else { return "Off" }
        guard let staged = sharingGate.staged else { return "Off" }
        guard isRunning, pausedTask == nil, connection != nil, authority?.isActive == true,
              let executor, !executor.captureHeld, !executor.scopeRevoked, !executor.hasSensitiveContent,
              staged == sharingScope, let target = boundTarget, targetIsCurrent else { return "Paused" }
        if screenCaptureEnabled {
            guard let stream = windowStream, stream.target == target, stream.consentIsCurrent else { return "Paused" }
            if pictures && sharingGate.stagedIncludesPictures {
                return sharingGate.confirmedObservation == observationGeneration && pipHasWindowFrame
                    ? "On" : "Waiting for window"
            }
        }
        // The matching AX send completed. This is not proof of provider receipt.
        guard text, !sharingGate.stagedIncludesPictures else { return "Off" }
        guard sharingGate.confirmedObservation == observationGeneration else { return "Paused" }
        return screenCaptureEnabled && sharingGate.confirmedWindowText ? "Text only" : "Control names only"
    }
}

extension SettingsScreen {
    @ViewBuilder var taskPermissions: some View {
        CardSection("During a task") {
            SettingRow("Window sharing", detail: "Basic control names may go online. Sharing file names and row details requires a chosen window and provider permission.") {
                Text(content.windowSharingStatus)
            }
            RowDivider()
            SettingRow("Sensitive actions", detail: "Ask before sends, purchases or deletion.") {
                Text("Approval required")
            }
        }
    }

    @ViewBuilder var taskHistory: some View {
        CardSection("History on this Mac") {
            ToggleRow("Save tasks in History", detail: historyNote, isOn: $content.saveHistory)
            RowDivider()
            SettingRow("Task history", detail: "Find past requests, outcomes and receipts.") {
                Button("Open History") { send(.history) }
            }
            RowDivider()
            SettingRow("Clear task history", detail: "Keep saved app notes and records of uncertain changes.") {
                Button("Clear history…", role: .destructive) { deletion = .history }.buttonStyle(.canopyDanger)
            }
        }
    }

    @ViewBuilder var taskMemory: some View {
        CardSection("Memory") {
            ToggleRow("Remember app hints",
                      detail: "Reuse verified scrolling and window placement hints for local Act tasks in this conversation. Hints expire after 30 minutes.",
                      isOn: $content.learnAppHints).disabled(!content.canChangeAppHints)
            if content.hasAppHints {
                RowDivider()
                SettingRow("Current conversation") {
                    Button("Forget hints") { send(.forgetAppHints) }.disabled(!content.canChangeAppHints)
                }
            }
            RowDivider()
            ForEach(content.notes, id: \.self) { name in
                SettingRow(name) { Button("Edit note") { send(.editNote(name)) }.accessibilityLabel("Edit note for \(name)") }
                RowDivider()
            }
            SettingRow("Notes about apps", detail: "Review, add or remove saved notes.") {
                Button("Add note") { send(.addNote) }
            }
            RowDivider()
            SettingRow("Delete saved memory", detail: "Remove app notes and hints. Keep task history and API keys.") {
                Button("Delete memory…", role: .destructive) { deletion = .notes }.buttonStyle(.canopyDanger)
            }
        }
    }
}
