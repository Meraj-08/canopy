import CanopyBrainClient
import SwiftUI

@MainActor
private final class SettingsKeyEditorModel: ObservableObject {
    @Published var selectedKey = "GEMINI_API_KEY"
    @Published var newKeyValue = ""
    @Published var statusMessage = ""
    @Published var showDiagnostics = false
    @Published var showClaudeExternalAgent = false
    private let keychain = KeychainStore()

    func saveKey(onChange: () -> Void) {
        guard !newKeyValue.isEmpty else { return }
        do {
            try keychain.setSecret(newKeyValue, for: selectedKey)
            statusMessage = "Saved \(selectedKey) (\(KeychainStore.maskedPreview(newKeyValue)))"
            newKeyValue = ""
            onChange()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    func deleteKey(onChange: () -> Void) {
        do {
            try keychain.deleteSecret(for: selectedKey)
            statusMessage = "Removed \(selectedKey)"
            onChange()
        } catch {
            statusMessage = "Could not remove the key."
        }
    }
}

/// Native macOS Settings view for models, Keychain API keys, cursor speed, Drive-mode consent, and spend cap.
public struct CanopySettingsView: View {
    @ObservedObject var liveSession: LiveSessionController
    var shortcut: AssistantShortcutController? = nil
    @AppStorage("canopy.subscriptionAllowCloud") private var subscriptionCloud = false
    @AppStorage("canopy.integrationMode") private var integrationModeRaw = BrainIntegrationMode.canopyUsesPlanner.rawValue
    @AppStorage("canopy.providerChain") private var providerChain = ""
    @AppStorage("canopy.localOnly") private var storedLocalOnly: Bool?
    var localOnly: Bool { storedLocalOnly ?? Preferences.localOnly(liveSession.defaults) }

    init(liveSession: LiveSessionController, shortcut: AssistantShortcutController? = nil) {
        self.liveSession = liveSession
        self.shortcut = shortcut
        _storedLocalOnly = AppStorage("canopy.localOnly", store: liveSession.defaults)
    }
    @AppStorage("canopy.maxSpendUSD") private var maxSpendUSD = 2.0
    @AppStorage("canopy.savedRouteDigest") private var savedRouteDigest = ""
    @AppStorage("canopy.driveConsent") private var driveConsent = false
    @AppStorage("canopy.confirmations") private var confirmations = true
    @AppStorage("canopy.cursorSpeed") private var cursorSpeed = CursorSpeedPreset.normal.rawValue
    @AppStorage("canopy.autoStartBrain") private var autoStartBrain = true

    @StateObject private var keyEditor = SettingsKeyEditorModel()

    public var body: some View {
        let mode = BrainIntegrationMode(rawValue: integrationModeRaw) ?? .canopyUsesPlanner
        Form {
            Section("Voice") { VoiceOptions(choice: liveSession.voiceChoice, showCatalog: true) }
            Section("Integration Direction") {
                Picker("Mode", selection: $integrationModeRaw) {
                    ForEach(BrainIntegrationMode.allCases, id: \.rawValue) { item in
                        Text(item.title).tag(item.rawValue)
                    }
                }
                .onChange(of: integrationModeRaw) { _, _ in
                    savedRouteDigest = ""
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
                            get: {
                                providerChain.components(separatedBy: ",")
                                    .filter { !PlannerModelSelection.isRetired($0) }.joined(separator: ",")
                            },
                            set: { providerChain = $0 }
                        ))
                            .onChange(of: providerChain) { _, _ in
                                savedRouteDigest = ""
                                liveSession.plannerPrivacyChanged()
                            }
                    }
                    Toggle("Allow subscription providers to receive planner context", isOn: $subscriptionCloud)
                        .disabled(localOnly)
                        .onChange(of: subscriptionCloud) { _, _ in
                            savedRouteDigest = ""
                            liveSession.plannerPrivacyChanged()
                        }
                    Toggle("Local-only privacy mode (block cloud fallbacks & remote STT)", isOn: Binding(
                        get: { localOnly }, set: { storedLocalOnly = $0 }))
                        .onChange(of: localOnly) { _, _ in
                            savedRouteDigest = ""
                            liveSession.plannerPrivacyChanged()
                        }
                    if let choice = liveSession.activeTextChoice {
                        let revision = liveSession.sharingRevision
                        Toggle("Also send file and note names and on-screen text to \(choice.company) (\(choice.model.modelID))", isOn: Binding(
                            get: { liveSession.activeTextChoice == choice && choice.sendNamesAndText },
                            set: { liveSession.setTaskText($0, for: choice, revision: revision) }))
                    }
                    Toggle("Start local Canopy Brain automatically", isOn: $autoStartBrain)
                    if !savedRouteDigest.isEmpty {
                        HStack {
                            Text("Approved Route Digest")
                            Spacer()
                            Text(String(savedRouteDigest.prefix(12))).font(.caption.monospaced()).foregroundStyle(.secondary)
                            Button("Clear") { savedRouteDigest = "" }.controlSize(.small)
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
                    Toggle("Start local Canopy Brain automatically", isOn: $autoStartBrain)
                }
            }

            Section("API Keys (macOS Keychain)") {
                Picker("Variable", selection: $keyEditor.selectedKey) {
                    ForEach(BrainProcessManager.knownKeyEnvVars, id: \.self) { Text($0).tag($0) }
                }
                SecureField("Enter API Key", text: $keyEditor.newKeyValue)
                HStack {
                    Button("Save Key") { keyEditor.saveKey(onChange: liveSession.plannerPrivacyChanged) }
                    Button("Delete Key", role: .destructive) { keyEditor.deleteKey(onChange: liveSession.plannerPrivacyChanged) }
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
                Toggle("Allow Drive mode (real mouse & keyboard)", isOn: $driveConsent)
                Toggle("Review proposed edits before applying them", isOn: $confirmations)
                Text("Turning this off blocks edits that need approval. Complete payments, sends and deletions manually.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Cursor Speed", selection: $cursorSpeed) {
                    ForEach(CursorSpeedPreset.allCases, id: \.rawValue) { preset in
                        Text(preset.rawValue).tag(preset.rawValue)
                    }
                }
                HStack {
                    Text("Session BudgetGuard Cap")
                    Spacer()
                    Text(String(format: "$%.2f", maxSpendUSD)).monospacedDigit()
                }
                Slider(value: $maxSpendUSD, in: 0.25...50.0, step: 0.25)
                    .onChange(of: maxSpendUSD) { _, _ in savedRouteDigest = "" }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 520)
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
