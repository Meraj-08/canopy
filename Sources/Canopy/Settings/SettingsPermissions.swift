import CanopyBrainClient
import SwiftUI

extension LiveSessionController {
    var windowSharingStatus: String {
        guard screenCaptureEnabled else { return "Off" }
        guard let stream = windowStream, stream.consentIsCurrent,
              executor?.captureHeld != true, executor?.scopeRevoked != true,
              executor?.hasSensitiveContent != true else { return "Paused" }
        if picturesAllowed { return pipHasWindowFrame ? "On" : "Waiting for window" }
        return textAllowed ? "Text only" : "Off"
    }
}

extension SettingsScreen {
    @ViewBuilder var taskPermissions: some View {
        CardSection("During a task") {
            SettingRow("Window sharing", detail: "Only the window you choose can be shared with the permitted providers below.") {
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
