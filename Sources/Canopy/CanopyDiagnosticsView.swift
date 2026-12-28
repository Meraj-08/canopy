import AppKit
import CanopyBrainClient
import SwiftUI

@MainActor
private final class DiagnosticsPresentation: ObservableObject {
    @Published var permissions = PermissionManager.currentSnapshot()
    @Published var copied = false
}

@MainActor
private struct ObservedShortcutDiagnosticsView: View {
    @ObservedObject var liveSession: LiveSessionController
    @ObservedObject var shortcut: AssistantShortcutController
    @ObservedObject var local: DiagnosticsPresentation
    let dismiss: DismissAction

    var body: some View {
        CanopyDiagnosticsContent(
            liveSession: liveSession,
            shortcutReadiness: shortcut.readiness,
            local: local,
            dismiss: dismiss
        )
    }
}

/// Read-only recipient and failure diagnostics for the command panel, Workspace, and Settings.
/// Opening this view only rereads local permission state. It never requests access,
/// probes a provider, starts capture, or opens another application.
public struct CanopyDiagnosticsView: View {
    @ObservedObject var liveSession: LiveSessionController
    var shortcut: AssistantShortcutController? = nil
    @Environment(\.dismiss) private var dismiss
    @StateObject private var local = DiagnosticsPresentation()

    init(liveSession: LiveSessionController, shortcut: AssistantShortcutController? = nil) {
        self.liveSession = liveSession
        self.shortcut = shortcut
    }

    public var body: some View {
        if let shortcut {
            ObservedShortcutDiagnosticsView(
                liveSession: liveSession,
                shortcut: shortcut,
                local: local,
                dismiss: dismiss
            )
        } else {
            CanopyDiagnosticsContent(
                liveSession: liveSession,
                shortcutReadiness: nil,
                local: local,
                dismiss: dismiss
            )
        }
    }
}

@MainActor
private struct CanopyDiagnosticsContent: View {
    @ObservedObject var liveSession: LiveSessionController
    @ObservedObject var timing: ResponseTiming
    let shortcutReadiness: CanopyShortcutReadiness?
    @ObservedObject var local: DiagnosticsPresentation
    let dismiss: DismissAction

    init(
        liveSession: LiveSessionController,
        shortcutReadiness: CanopyShortcutReadiness?,
        local: DiagnosticsPresentation,
        dismiss: DismissAction
    ) {
        self.liveSession = liveSession
        self.timing = liveSession.responseTiming
        self.shortcutReadiness = shortcutReadiness
        self.local = local
        self.dismiss = dismiss
    }

    var body: some View {
        let _ = timing.revision
        let snapshot = CanopyDiagnosticsModel.snapshot(
            liveSession: liveSession,
            permissions: local.permissions,
            shortcut: shortcutReadiness
        )
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Diagnostics & data recipients", systemImage: "stethoscope")
                        .font(.title2.bold())
                    Text("Current local state, fixed remedies, and a content-free support report.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(20)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    section("Current session") {
                        stateRow("Mode", value: modeTitle(snapshot.activeMode))
                        stateRow("Canopy Brain", value: connectionTitle(snapshot.connectionState))
                        stateRow("App target", value: snapshot.targetTitle)
                        stateRow("Microphone capture", value: snapshot.microphoneCaptureTitle)
                        stateRow("Window capture", value: snapshot.windowCaptureTitle)
                        if let shortcut = snapshot.shortcut {
                            stateRow("Global shortcut", value: shortcut.title)
                        }
                        if snapshot.unresolvedEffectCount > 0 {
                            Label(
                                "\(snapshot.unresolvedEffectCount) unresolved desktop effect(s) need manual inspection.",
                                systemImage: "exclamationmark.triangle.fill"
                            )
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    section("Response & Stop timing") {
                        Text("Bounded to the last \(snapshot.timingCapacity) samples per metric on one monotonic clock (\(snapshot.timingClockOrigin)). Acknowledgement and display-sync presentation estimates (Core Animation commit + next display link on a registered feedback window; not proof of pixels on screen) are reported separately; missing data stays unmeasured, never zero. No task text, app names, or content.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if snapshot.timingMetrics.isEmpty {
                            Text("No measurements · n=0")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(snapshot.timingMetrics) { metric in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Text(metric.label)
                                            .font(.callout.weight(.semibold))
                                        Spacer(minLength: 4)
                                        Text(metric.stage.title)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(metric.summary)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(timingTint(metric))
                                        .textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if metric.id != snapshot.timingMetrics.last?.id { Divider() }
                            }
                        }
                        if snapshot.timingClockMismatches > 0 || snapshot.timingOutOfOrder > 0 {
                            Text("Rejected as missing: \(snapshot.timingClockMismatches) clock-mismatch, \(snapshot.timingOutOfOrder) out-of-order.")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }

                    section("Who can receive data") {
                        recipientRow(
                            "Planner",
                            recipient: snapshot.plannerRecipient,
                            detail: snapshot.integrationMode == .externalAgentUsesCanopy
                                ? "The external agent’s own planner and recipients are outside Canopy’s visibility."
                                : "Can receive the typed goal and sanitized Accessibility labels when a request is submitted."
                        )
                        if let fallback = snapshot.plannerFallbackRecipient {
                            stateRow("Configured planner fallback", value: fallback.title)
                        }
                        recipientRow(
                            "Speech-to-text",
                            recipient: snapshot.speechRecipient,
                            detail: snapshot.speechRecipient == .openAI
                                ? "With live OpenAI transcription, captured audio is sent before wake-word filtering. Nothing is sent while microphone capture is off."
                                : "Local speech keeps audio on this Mac. Submitted transcripts can go to the planner. Replies are written."
                        )
                        recipientRow(
                            "Window images",
                            recipientTitle: snapshot.windowRecipientTitle,
                            detail: "Only an eligible, authorized single-window image can be shared. Ambiguous or secure scope holds the image; this panel does not inspect it."
                        )
                        if snapshot.localOnly {
                            Label("Local-only privacy mode blocks cloud planner fallbacks and remote transcription in the planner path.", systemImage: "lock.shield")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    section("Permissions on this Mac") {
                        permissionRow(.accessibility, granted: snapshot.permissions.accessibility)
                        permissionRow(.screenRecording, granted: snapshot.permissions.screenRecording)
                        permissionRow(.microphone, granted: snapshot.permissions.microphone)
                        permissionRow(.inputMonitoring, granted: snapshot.permissions.inputMonitoring)
                        permissionRow(.camera, granted: snapshot.permissions.camera)
                        Text("Not granted can include not yet requested or restricted. Use the named macOS Privacy & Security pane yourself; this sheet has no grant or settings-launch controls.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    section("Recommended next steps") {
                        if snapshot.issues.isEmpty {
                            Label("No actionable issue is visible in the available state.", systemImage: "checkmark.circle")
                                .foregroundStyle(.green)
                            Text("Unknown route, target, or last-frame details remain unknown; Canopy does not fill those gaps with a probe.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            ForEach(snapshot.issues, id: \.self) { issue in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(issue.title).font(.callout.weight(.semibold))
                                    Text(issue.remedy)
                                        .font(.callout)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                if issue != snapshot.issues.last { Divider() }
                            }
                        }
                    }

                    section("Support report") {
                        Text("Allowlisted state only. Goals, replies, free-form failures, Accessibility content, paths, endpoints, app identifiers, credentials, audio, and images are never included.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(snapshot.supportReport)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8))
                        HStack {
                            Button(local.copied ? "Copied" : "Copy support report") {
                                copyReport(snapshot.supportReport)
                            }
                            .buttonStyle(.borderedProminent)
                            if local.copied {
                                Text("Only the report above was copied.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(20)
            }
        }
        .frame(width: 660, height: 720)
        .onAppear(perform: refreshPermissions)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshPermissions()
        }
    }

    private func refreshPermissions() {
        local.permissions = PermissionManager.currentSnapshot()
    }

    private func copyReport(_ report: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        local.copied = true
    }

    private func section<Content: View>(
        _ title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline)
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
    }

    private func stateRow(_ title: String, value: String) -> some View {
        LabeledContent {
            Text(value)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        } label: {
            Text(title).foregroundStyle(.secondary)
        }
    }

    private func recipientRow(
        _ title: String,
        recipient: CanopyDiagnosticRecipient,
        detail: String
    ) -> some View {
        recipientRow(title, recipientTitle: recipient.title, detail: detail)
    }

    private func recipientRow(
        _ title: String,
        recipientTitle: String,
        detail: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.callout.weight(.semibold))
            Text(recipientTitle).textSelection(.enabled)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func timingTint(_ metric: CanopyDiagnosticTimingMetric) -> Color {
        guard metric.hasMeasurements, let withinBudget = metric.withinBudget else {
            return .secondary
        }
        return withinBudget ? .green : .orange
    }

    private func permissionRow(_ permission: CanopyPermission, granted: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(permission.rawValue)
            Spacer()
            Label(granted ? "Granted" : "Not granted", systemImage: granted ? "checkmark.circle.fill" : "xmark.circle")
                .foregroundStyle(granted ? .green : .secondary)
        }
        .accessibilityLabel("\(permission.rawValue): \(granted ? "granted" : "not granted")")
    }

    private func modeTitle(_ mode: BrainExecutionMode) -> String {
        switch mode {
        case .dryRun: "Plan only"
        case .guide: "Guide"
        case .background, .drive: "Act"
        }
    }

    private func connectionTitle(_ state: BrainConnectionState) -> String {
        switch state {
        case .disconnected: "Disconnected"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .stopped: "Stopped"
        }
    }
}
