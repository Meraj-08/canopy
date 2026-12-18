import CanopyBrainClient
import SwiftUI

@MainActor
private final class SettingsKeyEditorModel: ObservableObject {
    @Published var selectedKey = "GEMINI_API_KEY"
    @Published var newKeyValue = ""
    @Published var statusMessage = ""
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
    @AppStorage("canopy.providerChain") private var providerChain = "gemini:gemini-2.5-flash,ollama:qwen2.5-vl"
    @AppStorage("canopy.maxSpendUSD") private var maxSpendUSD = 2.0
    @AppStorage("canopy.driveConsent") private var driveConsent = false
    @AppStorage("canopy.confirmations") private var confirmations = true
    @AppStorage("canopy.cursorSpeed") private var cursorSpeed = CursorSpeedPreset.normal.rawValue
    @AppStorage("canopy.autoStartBrain") private var autoStartBrain = true

    @StateObject private var keyEditor = SettingsKeyEditorModel()

    public init() {}

    public var body: some View {
        Form {
            Section("Models & Auto-Failover") {
                TextField("Provider Chain", text: $providerChain)
                Toggle("Start local Canopy Brain automatically", isOn: $autoStartBrain)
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

            Section("Safety, Speed & Spend Cap") {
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
            }
        }
        .formStyle(.grouped)
        .frame(width: 480, height: 420)
    }
}
