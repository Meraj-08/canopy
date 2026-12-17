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
    @Published var providerChain = "gemini:gemini-2.5-flash,ollama:qwen2.5-vl"
    @Published var keyEnvName = "GEMINI_API_KEY"
    @Published var apiKeyInput = ""
    @Published var maxSpendUSD: Double = 2.0
    @Published var allowDriveMode = false
    @Published var keySavedNotice = ""
    private let keychain = KeychainStore()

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
                    Button("Start Dry-Run", action: onFinish)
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
                Text("Enter a single provider or a comma-separated failover chain:")
                    .font(.callout)
                TextField("gemini:gemini-2.5-flash,ollama:qwen2.5-vl", text: $state.providerChain)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("Demo (No Key)") { state.providerChain = "fake:demo" }
                    Button("Gemini + Local") { state.providerChain = "gemini:gemini-2.5-flash,ollama:qwen2.5-vl" }
                    Button("100% Local") { state.providerChain = "ollama:qwen2.5-vl,lmstudio:qwen2.5-vl-7b" }
                }
                .controlSize(.small)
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
                Text("Provider chain: \(state.providerChain)").font(.caption.monospaced())
                Text(String(format: "Spend cap: $%.2f · Drive mode: %@", state.maxSpendUSD, state.allowDriveMode ? "Allowed" : "Locked"))
                    .font(.caption.monospaced())
            }
        }
    }
}
