import AppKit
import CanopyBrainClient
import SwiftUI

public enum OnboardingStep: Int, CaseIterable, Sendable {
    case welcome = 1
    case permissions = 2
    case model = 3
    case apiKey = 4
    case safety = 5
    case ready = 6

    public var title: String {
        switch self {
        case .welcome: "Welcome to Canopy v2"
        case .permissions: "macOS Permissions"
        case .model: "Pick Your Model Chain"
        case .apiKey: "API Key (macOS Keychain)"
        case .safety: "Safety & Spend Cap"
        case .ready: "Ready for Dry-Run"
        }
    }
}

@MainActor
private final class OnboardingViewModel: ObservableObject {
    @Published var step: OnboardingStep = .welcome
    @Published var permissions = PermissionManager.currentSnapshot()
    @Published var integrationMode: BrainIntegrationMode = .canopyUsesPlanner
    @Published var providerChain = "fake:demo"
    @Published var localOnly = false
    @Published var keyEnvName = "GEMINI_API_KEY"
    @Published var apiKeyInput = ""
    @Published var maxSpendUSD: Double = 2.0
    @Published var allowDriveMode = false
    @Published var keySavedNotice = ""
    private let keychain = KeychainStore()

    init(defaults: UserDefaults = .standard) {
        if let rawMode = defaults.string(forKey: "canopy.integrationMode"),
           let parsed = BrainIntegrationMode(rawValue: rawMode) {
            integrationMode = parsed
        }
        if let savedChain = defaults.string(forKey: "canopy.providerChain"), !savedChain.isEmpty {
            providerChain = savedChain
        }
        localOnly = defaults.bool(forKey: "canopy.localOnly")
        let savedCap = defaults.double(forKey: "canopy.maxSpendUSD")
        if savedCap > 0 { maxSpendUSD = savedCap }
        allowDriveMode = defaults.bool(forKey: "canopy.driveConsent")
    }

    func persist(to defaults: UserDefaults = .standard) {
        defaults.set(integrationMode.rawValue, forKey: "canopy.integrationMode")
        defaults.set(providerChain.trimmingCharacters(in: .whitespacesAndNewlines), forKey: "canopy.providerChain")
        defaults.set(localOnly, forKey: "canopy.localOnly")
        defaults.set(maxSpendUSD, forKey: "canopy.maxSpendUSD")
        defaults.set(allowDriveMode, forKey: "canopy.driveConsent")
        defaults.removeObject(forKey: "canopy.savedRouteDigest")
    }

    func saveKey() {
        guard !apiKeyInput.isEmpty else { return }
        do {
            try keychain.setSecret(apiKeyInput, for: keyEnvName)
            keySavedNotice = "Saved \(keyEnvName) (\(KeychainStore.maskedPreview(apiKeyInput)))"
            apiKeyInput = ""
        } catch {
            keySavedNotice = error.localizedDescription
        }
    }

    func refreshPermissions() {
        permissions = PermissionManager.currentSnapshot()
    }
}

public struct OnboardingView: View {
    @StateObject private var state = OnboardingViewModel()
    public let onFinish: () -> Void

    public init(onFinish: @escaping () -> Void) {
        self.onFinish = onFinish
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Label("Canopy Setup", systemImage: "leaf.fill")
                    .font(.title3.bold())
                    .foregroundStyle(.green)
                Spacer()
                Text("Step \(state.step.rawValue) of \(OnboardingStep.allCases.count)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            ProgressView(value: Double(state.step.rawValue), total: Double(OnboardingStep.allCases.count))

            Text(state.step.title).font(.headline)

            stepContent
                .frame(maxWidth: .infinity, minHeight: 190, alignment: .topLeading)

            HStack {
                if state.step.rawValue > 1 {
                    Button("Back") {
                        if let prev = OnboardingStep(rawValue: state.step.rawValue - 1) { state.step = prev }
                    }
                }
                Spacer()
                if state.step == .ready {
                    Button("Start Dry-Run") {
                        state.persist()
                        onFinish()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("Continue") {
                        if let next = OnboardingStep(rawValue: state.step.rawValue + 1) { state.step = next }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(22)
        .frame(width: 520)
    }

    @ViewBuilder
    private var stepContent: some View {
        switch state.step {
        case .welcome:
            VStack(alignment: .leading, spacing: 10) {
                Text("Talk or type in English, Hindi, or Hinglish. Canopy sees your screen, acts inside apps without stealing your mouse, and verifies every step.")
                Label("Single-use HMAC dispatch permits & Esc×2 kill-switch", systemImage: "shield.checkered")
                Label("Privacy Shield scrubs API keys, cards, and OTPs before egress", systemImage: "eye.slash")
                Label("BudgetGuard enforces hard USD spend caps per session", systemImage: "dollarsign.circle")
            }
            .font(.callout)

        case .permissions:
            VStack(alignment: .leading, spacing: 10) {
                ForEach(CanopyPermission.allCases) { perm in
                    HStack {
                        Image(systemName: state.permissions.isGranted(perm) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(state.permissions.isGranted(perm) ? .green : .secondary)
                        VStack(alignment: .leading) {
                            Text(perm.rawValue).font(.callout.weight(.semibold))
                            Text(perm.rationale).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Open") { NSWorkspace.shared.open(perm.systemSettingsURL) }
                            .controlSize(.small)
                    }
                }
                Button("Refresh Status") { state.refreshPermissions() }
                    .controlSize(.small)
            }

        case .model:
            VStack(alignment: .leading, spacing: 10) {
                Picker("Integration", selection: $state.integrationMode) {
                    ForEach(BrainIntegrationMode.allCases, id: \.rawValue) { item in
                        Text(item.title).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                Text(state.integrationMode.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if state.integrationMode == .canopyUsesPlanner {
                    Text("Provider or comma-separated failover chain:")
                        .font(.callout)
                    TextField("gemini:gemini-2.5-flash,ollama:qwen2.5-vl", text: $state.providerChain)
                        .textFieldStyle(.roundedBorder)
                    Toggle("Local-only privacy mode (block cloud fallback & remote STT)", isOn: $state.localOnly)
                        .font(.callout)
                    HStack {
                        Button("Demo (No Key)") {
                            state.providerChain = "fake:demo"
                            state.localOnly = true
                        }
                        Button("Gemini + Local") {
                            state.providerChain = "gemini:gemini-2.5-flash,ollama:qwen2.5-vl"
                            state.localOnly = false
                        }
                        Button("100% Local") {
                            state.providerChain = "ollama:qwen2.5-vl,lmstudio:qwen2.5-vl-7b"
                            state.localOnly = true
                        }
                    }
                    .controlSize(.small)
                } else {
                    Text("External MCP clients must be paired locally. Canopy will not invoke nested tools or fall back to paid APIs.")
                        .font(.callout)
                }
            }

        case .apiKey:
            VStack(alignment: .leading, spacing: 10) {
                Text("Keys are stored only in your macOS login Keychain — never written to disk.")
                    .font(.callout)
                Picker("Provider Key", selection: $state.keyEnvName) {
                    ForEach(BrainProcessManager.knownKeyEnvVars, id: \.self) { Text($0).tag($0) }
                }
                SecureField("Paste API key (skip for fake:demo or Ollama)", text: $state.apiKeyInput)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("Save to Keychain") { state.saveKey() }
                        .disabled(state.apiKeyInput.isEmpty)
                    if !state.keySavedNotice.isEmpty {
                        Text(state.keySavedNotice).font(.caption).foregroundStyle(.green)
                    }
                }
            }

        case .safety:
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Session BudgetGuard Cap:")
                    Spacer()
                    Text(String(format: "$%.2f", state.maxSpendUSD)).font(.body.monospacedDigit().bold())
                }
                Slider(value: $state.maxSpendUSD, in: 0.25...20.0, step: 0.25)
                Toggle("Allow Drive mode (real mouse & keyboard takeover)", isOn: $state.allowDriveMode)
                Text("Press Esc twice within 1 second at any time to stop Canopy immediately.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

        case .ready:
            VStack(alignment: .leading, spacing: 10) {
                Text("Canopy starts in Dry-Run mode so you can watch its plans and visual overlay before granting live control.")
                    .font(.callout)
                Text("Direction: \(state.integrationMode.title)").font(.caption.monospaced())
                Text("Provider chain: \(state.providerChain) · Local-only: \(state.localOnly ? "Yes" : "No")")
                    .font(.caption.monospaced())
                Text(String(format: "Spend cap: $%.2f · Drive mode: %@", state.maxSpendUSD, state.allowDriveMode ? "Allowed" : "Locked"))
                    .font(.caption.monospaced())
            }
        }
    }
}
