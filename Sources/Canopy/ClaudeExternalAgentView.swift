import CanopyBrainClient
import SwiftUI

@MainActor
private final class ClaudeExternalAgentPresentation: ObservableObject {
    @Published var promptInput = ""
    @Published var pendingHandoffPreview: ClaudeHandoffPackage?
}

/// Native macOS sheet for Canopy's local opt-in Claude Code external agent.
struct ClaudeExternalAgentView: View {
    @ObservedObject var liveSession: LiveSessionController
    @ObservedObject var controller: ClaudeExternalAgentController
    let draftGoal: String
    @Environment(\.dismiss) private var dismiss

    @StateObject private var presentation = ClaudeExternalAgentPresentation()

    private var handoffCandidate: ClaudeHandoffPackage? {
        liveSession.buildHandoffPackage(
            draftGoal: draftGoal,
            mcpAttached: controller.attachCanopyMCP,
            mcpStatus: controller.effectiveMCPStatus
        )
    }

    var body: some View {
        ScrollView {
            content
        }
        .frame(width: 680, height: 660)
        .task {
            await controller.refreshStatus(liveSession: liveSession)
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Claude Code External Agent").font(.title2.bold())
                    Text("Claude Code uses its own billing and permissions. Canopy’s spend cap applies only to Canopy.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh") {
                    Task { await controller.refreshStatus(liveSession: liveSession) }
                }
                .disabled(controller.isRefreshing)
                Button(controller.isSessionActive ? "Hide Session" : "Done") { dismiss() }
            }

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    Toggle("Enable local Claude Code external agent (opt-in, disabled by default)", isOn: Binding(
                        get: { controller.optInEnabled },
                        set: { controller.setOptIn($0, liveSession: liveSession) }
                    ))
                    Text("Local development uses your own unmodified `claude` CLI and `claude-agent-acp`. Canopy does not bundle or host Claude Code. Distributing or hosting a third-party product with Claude Code consumer subscriptions requires an applicable Anthropic commercial agreement.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            HStack(alignment: .top, spacing: 12) {
                GroupBox("CLI & Native Sign-In") {
                    VStack(alignment: .leading, spacing: 8) {
                        statusRow("Claude CLI", value: controller.status?.claudeBinary.installed == true ? "Installed" : "Not found")
                        statusRow("claude-agent-acp", value: controller.status?.acpAdapter.installed == true ? "Installed" : "Not found")
                        statusRow("Native Sign-In", value: authSummary)
                        Picker("Auth method", selection: $controller.selectedAuthMethod) {
                            ForEach(ClaudeExternalAuthMethod.allCases) { method in
                                Text(method.title).tag(method)
                            }
                        }
                        .controlSize(.small)
                        Button(controller.isLoggingIn ? "Waiting for official CLI sign-in…" : "Sign in via official Claude CLI") {
                            Task { await controller.signIn(liveSession: liveSession) }
                        }
                        .disabled(!controller.canStartSession)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("Canopy MCP (Verified Independently)") {
                    VStack(alignment: .leading, spacing: 8) {
                        let mcp = controller.effectiveMCPStatus
                        statusRow("Native pairing", value: mcp?.native ?? "unknown")
                        statusRow("Managed policy", value: mcp?.managedPolicy ?? "unknown")
                        statusRow("Agent MCP tools", value: mcp?.externalAgentMCP ?? "unknown")
                        Toggle("Attach scoped paired Canopy MCP", isOn: $controller.attachCanopyMCP)
                            .disabled(!controller.optInEnabled || controller.isStarting || controller.isSessionActive)
                            .onChange(of: controller.attachCanopyMCP) { _, _ in
                                Task { await controller.refreshStatus(liveSession: liveSession) }
                            }
                        Text(mcp?.detail ?? "Checked independently of sign-in and ACP. Managed settings may disable client MCP servers.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            GroupBox("Explicit Safe Handoff (No Replay)") {
                HStack(alignment: .center, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        if let candidate = handoffCandidate {
                            Text("Goal: \(candidate.goal)").font(.callout)
                            DisclosureGroup("Review shared progress") {
                                Text(candidate.targetApp ?? "No target app")
                                Text(candidate.progressSummary)
                                ForEach(candidate.verifiedActions + candidate.unresolvedActions, id: \.actionID) { item in
                                    Text("\(item.status) · \(item.action) · \(item.target) · \(item.evidence)")
                                }
                            }.font(.caption)
                            Text("Mode: \(candidate.mode) · \(candidate.verifiedActions.count) verified completed action(s) marked DO NOT REPLAY · \(candidate.unresolvedActions.count) unresolved")
                                .font(.caption).foregroundStyle(.secondary)
                        } else if !RequestGuard.allows(draftGoal) {
                            Text(RequestGuard.refusal).font(.caption)
                        } else {
                            Text("Enter a goal, then finish or stop the current task and turn off Live before handing off.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("Hand off to Claude Code…") {
                        presentation.pendingHandoffPreview = handoffCandidate
                    }
                    .disabled(!controller.optInEnabled || handoffCandidate == nil || controller.isStarting || controller.isLoggingIn || controller.isTurnRunning)
                }
            }

            if let permission = controller.pendingPermission {
                GroupBox("ACP Permission Request") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(permission.title).font(.callout.bold())
                        if !permission.toolName.isEmpty {
                            Text("Tool: \(permission.toolName)").font(.caption).foregroundStyle(.secondary)
                        }
                        HStack {
                            ForEach(permission.options) { option in
                                Button(option.name) {
                                    Task { await controller.respondToPermission(optionID: option.optionID) }
                                }
                                .controlSize(.small)
                            }
                            Spacer()
                            Button("Cancel / Deny", role: .destructive) {
                                Task { await controller.respondToPermission(optionID: nil) }
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }

            GroupBox("Live ACP Session & Output") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        TextField("Workspace directory", text: $controller.workspacePath)
                            .textFieldStyle(.roundedBorder)
                            .disabled(controller.isSessionActive || controller.isStarting)
                        if controller.isSessionActive || controller.isStarting {
                            Button("Cancel Turn", role: .destructive) {
                                Task { await controller.cancelTurn() }
                            }
                            .disabled(!controller.isTurnRunning)
                            Button("Stop Session") {
                                Task { await controller.stopSession(liveSession: liveSession) }
                            }
                        } else {
                            Button("Start Session") {
                                Task { await controller.startSession(liveSession: liveSession) }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(!controller.canStartSession)
                        }
                    }

                    ScrollView {
                        Text(controller.outputLog.isEmpty ? "Session output will appear here." : controller.outputLog)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 140)
                    .padding(6)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 6))

                    if !controller.toolActivity.isEmpty {
                        Text("Recent tools: " + controller.toolActivity.suffix(3).joined(separator: " • "))
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    HStack {
                        TextField("Send a message to Claude Code…", text: $presentation.promptInput)
                            .textFieldStyle(.roundedBorder)
                            .disabled(!controller.isSessionActive || controller.isTurnRunning)
                            .onSubmit(submitPrompt)
                        Button("Send", action: submitPrompt)
                            .disabled(!controller.isSessionActive || controller.isTurnRunning
                                      || presentation.promptInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }

            if let error = controller.errorMessage {
                Text(error).font(.caption).foregroundStyle(.red)
            } else if let notice = controller.notice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(18)
        .confirmationDialog(
            "Hand off Canopy goal and progress to Claude Code?",
            isPresented: Binding(
                get: { presentation.pendingHandoffPreview != nil },
                set: { if !$0 { presentation.pendingHandoffPreview = nil } }
            ),
            titleVisibility: .visible,
            presenting: presentation.pendingHandoffPreview
        ) { pkg in
            Button("Send Handoff") {
                presentation.pendingHandoffPreview = nil
                Task { await controller.sendHandoff(pkg, liveSession: liveSession) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { pkg in
            Text("Send the goal, target app, summary and action evidence to Claude Code? \(pkg.verifiedActions.count) completed actions are marked against replay. \(pkg.unresolvedActions.count) uncertain actions require inspection. Claude Code usage may incur charges outside Canopy’s budget.")
        }
    }

    private var authSummary: String {
        guard let auth = controller.status?.auth else { return "Unchecked" }
        switch auth.authenticated {
        case true:
            let parts = [auth.authMethod, auth.subscriptionType].compactMap { $0 }
            return parts.isEmpty ? "Signed in" : "Signed in (\(parts.joined(separator: " / ")))"
        case false:
            return auth.code == "binary_missing" ? "CLI not installed" : "Sign-in required"
        default:
            return "Unknown"
        }
    }

    private func submitPrompt() {
        let text = presentation.promptInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, controller.acceptsPrompt(text) else { return }
        presentation.promptInput = ""
        Task { await controller.sendPrompt(text) }
    }

    private func statusRow(_ label: String, value: String) -> some View {
        HStack {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(value).font(.caption.monospaced())
        }
    }
}
