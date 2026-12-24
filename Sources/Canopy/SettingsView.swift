import CanopyBrainClient
import SwiftUI

@MainActor
private final class SettingsKeyEditorModel: ObservableObject {
    @Published var confirmOnline = false
    var shownRoute: LiveSessionController.OnlineConfirmation?
    @Published var editedChain: String?
    @Published var selectedKey = "GEMINI_API_KEY"
    @Published var newKeyValue = ""
    @Published var statusMessage = ""
    @Published var showDiagnostics = false
    @Published var showClaudeExternalAgent = false
    private let keychain = KeychainStore()

    func saveKey() {
        guard !newKeyValue.isEmpty else { return }
        do {
            try keychain.setSecret(newKeyValue, for: selectedKey)
            statusMessage = "Saved \(selectedKey) (\(KeychainStore.maskedPreview(newKeyValue)))"
            newKeyValue = ""
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func deleteKey() {
        try? keychain.deleteSecret(for: selectedKey)
        statusMessage = "Removed \(selectedKey)"
    }
}

/// Native macOS Settings view for models, Keychain API keys, cursor speed, Drive-mode consent, and spend cap.
public struct CanopySettingsView: View {
    @ObservedObject var liveSession: LiveSessionController
    var shortcut: AssistantShortcutController? = nil
    private var store: Preferences { liveSession.preferences }
    private var localOnly: Bool { liveSession.plannerLocalOnly }
    private var maxSpendUSD: Double { store.value.maxSpendUSD }
    private var savedRouteDigest: String { store.value.savedRouteDigest ?? "" }
    private var privacyChoice: Binding<Bool> {
        Binding(get: { localOnly }, set: { value in
            if !value, let route = liveSession.onlineConfirmation {
                keyEditor.shownRoute = route
                keyEditor.confirmOnline = true
            } else {
                store.update { $0.localOnly = value }
            }
        })
    }

    private func choice<Value>(_ key: WritableKeyPath<Preferences.Record, Value>) -> Binding<Value> {
        Binding(get: { store.value[keyPath: key] }, set: { value in
            store.update { $0[keyPath: key] = value }
        })
    }

    private var autoStart: Binding<Bool> {
        Binding(get: { store.value.autoStartBrain ?? true }, set: { value in
            store.update { $0.autoStartBrain = value }
        })
    }

    private var speed: Binding<String> {
        Binding(get: { store.value.cursorSpeed ?? CursorSpeedPreset.normal.rawValue }, set: { value in
            store.update { $0.cursorSpeed = value }
        })
    }

    @StateObject private var keyEditor = SettingsKeyEditorModel()

    public var body: some View {
        let mode = BrainIntegrationMode(rawValue: store.value.integration) ?? .canopyUsesPlanner
        Form {
            if store.unreadable {
                Text("Pip couldn’t read your saved settings. Your choices were not changed.")
                Button("Start with fresh settings") { store.startFresh() }
                Button("Quit") { NSApp.terminate(nil) }
            } else {
                settingsSections(mode)
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 520)
    }

    @ViewBuilder private func settingsSections(_ mode: BrainIntegrationMode) -> some View {
        Group {
            Section("Voice") { VoiceOptions(choice: liveSession.voiceChoice, showCatalog: true) }
            Section("Integration Direction") {
                Picker("Mode", selection: choice(\.integration)) {
                    ForEach(BrainIntegrationMode.allCases, id: \.rawValue) { item in
                        Text(item.title).tag(item.rawValue)
                    }
                }
                .onChange(of: store.value.integration) { _, _ in
                    liveSession.plannerPrivacyChanged()
                }
                Text(mode.summary)
                    .font(.caption).foregroundStyle(.secondary)
            }

            if mode == .canopyUsesPlanner {
                Section("Canopy uses a planner") {
                    PlannerModelPicker(session: liveSession)
                    DisclosureGroup("Advanced route configuration") {
                        TextField("Provider Chain", text: Binding(
                            get: { keyEditor.editedChain ?? store.value.providerChain },
                            set: { keyEditor.editedChain = $0 }
                        )).onSubmit {
                            guard let editedChain = keyEditor.editedChain else { return }
                            if store.update({ $0.providerChain = editedChain }) {
                                self.keyEditor.editedChain = nil
                                liveSession.plannerPrivacyChanged()
                            }
                        }
                    }
                    Toggle("Allow subscription providers to receive planner context", isOn: choice(\.subscriptionAllowCloud))
                        .disabled(localOnly)
                        .onChange(of: store.value.subscriptionAllowCloud) { _, _ in
                            liveSession.plannerPrivacyChanged()
                        }
                    Toggle("Local-only privacy mode (block cloud fallbacks & remote STT)", isOn: privacyChoice)
                        .alert("Use your saved online model?", isPresented: $keyEditor.confirmOnline) {
                            if let route = keyEditor.shownRoute, route.companies != nil {
                                Button("Allow online access") {
                                    if !liveSession.confirmOnline(route) {
                                        keyEditor.shownRoute = liveSession.onlineConfirmation
                                        Task { @MainActor in keyEditor.confirmOnline = keyEditor.shownRoute != nil }
                                    }
                                }
                            }
                            Button("Cancel", role: .cancel) {}
                        } message: {
                            if let names = keyEditor.shownRoute?.companies {
                                Text("Your requests and the context you share may go to these companies, including backups: \(names.joined(separator: ", ")).")
                            } else {
                                Text("Pip can’t identify every company that could receive your requests. Choose a different model first.")
                            }
                        }
                        .onChange(of: store.value) { old, new in
                            if !old.localOnly && new.localOnly, old.plannerRoutes.providers != new.plannerRoutes.providers,
                               let route = liveSession.onlineConfirmation {
                                keyEditor.shownRoute = route
                                keyEditor.confirmOnline = true
                            }
                        }
                        .onChange(of: localOnly) { _, _ in
                            liveSession.plannerPrivacyChanged()
                        }
                    Toggle("Start local Canopy Brain automatically", isOn: autoStart)
                    if !savedRouteDigest.isEmpty {
                        HStack {
                            Text("Approved Route Digest")
                            Spacer()
                            Text(String(savedRouteDigest.prefix(12))).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Button("Clear") { store.update { $0.savedRouteDigest = nil; $0.pairedRouteDigest = nil } }.controlSize(.small)
                        }
                    }
                }
            } else {
                Section("External agent uses Canopy") {
                    Text("Expose Canopy only through its local stdio MCP server (`canopy-brain mcp`). Native permissions, single-use permits, and Esc×2 Stop still govern every desktop action.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Run `canopy-brain mcp --status` to check native pairing. Check the external agent’s MCP tools separately. Managed settings can block client-provided MCP servers.")
                        .font(.caption).foregroundStyle(.secondary)
                    Text("Uses your own unmodified local `claude` CLI and `claude-agent-acp` with zero credential capture and no hidden planner routing. Distributing or hosting Claude Code consumer subscription integration requires an applicable Anthropic commercial agreement.")
                        .font(.caption2).foregroundStyle(.secondary)
                    Button("Open Claude Code External Agent…") {
                        keyEditor.showClaudeExternalAgent = true
                    }
                    Toggle("Start local Canopy Brain automatically", isOn: autoStart)
                }
            }

            Section("API Keys (macOS Keychain)") {
                Picker("Variable", selection: $keyEditor.selectedKey) {
                    ForEach(BrainProcessManager.knownKeyEnvVars, id: \.self) { Text($0).tag($0) }
                }
                SecureField("Enter API Key", text: $keyEditor.newKeyValue)
                HStack {
                    Button("Save Key") { keyEditor.saveKey() }
                    Button("Delete Key", role: .destructive) { keyEditor.deleteKey() }
                    Spacer()
                    if !keyEditor.statusMessage.isEmpty {
                        Text(keyEditor.statusMessage).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            Section("Privacy & Support") {
                Button("Diagnostics & data recipients…") { keyEditor.showDiagnostics = true }
                Text("See current capture, permissions, recipients, and fixed recovery steps. Copy an allowlisted report without goals, content, paths, credentials, audio, or images.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            AppNotesSettings(notes: liveSession.appNotes, conversations: liveSession.conversations)

            Section("Safety, Speed & Spend Cap") {
                PointerToleranceSetting()
                Toggle("Allow Drive mode (real mouse & keyboard)", isOn: choice(\.driveConsent))
                Toggle("Review proposed edits before applying them", isOn: choice(\.confirmations))
                Text("Turning this off blocks edits that need approval. Complete payments, sends and deletions manually.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Cursor Speed", selection: speed) {
                    ForEach(CursorSpeedPreset.allCases, id: \.rawValue) { preset in
                        Text(preset.rawValue).tag(preset.rawValue)
                    }
                }
                HStack {
                    Text("Session BudgetGuard Cap")
                    Spacer()
                    Text(String(format: "$%.2f", maxSpendUSD)).monospacedDigit()
                }
                Slider(value: choice(\.maxSpendUSD), in: 0.25...50.0, step: 0.25)

            }
        }
        .sheet(isPresented: $keyEditor.showClaudeExternalAgent) {
            ClaudeExternalAgentView(
                liveSession: liveSession,
                controller: liveSession.claudeExternalAgent,
                draftGoal: ""
            )
        }
        .sheet(isPresented: $keyEditor.showDiagnostics) {
            CanopyDiagnosticsView(liveSession: liveSession, shortcut: shortcut)
        }
    }
}
