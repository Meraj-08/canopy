import CanopyBrainClient
import Foundation
import SwiftUI

enum SetupAgentProvider: String, CaseIterable, Identifiable {
    case fake, ollama, lmstudio, openai, anthropic, gemini, openrouter

    var id: Self { self }

    var title: String {
        switch self {
        case .fake: "Demo"
        case .ollama: "Ollama"
        case .lmstudio: "LM Studio"
        case .openai: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Gemini"
        case .openrouter: "OpenRouter"
        }
    }

    static func forRoute(_ route: RoleRouteConfiguration) -> Self? {
        let vendor = route.providerSpec.split(separator: ":", maxSplits: 1).first
        return vendor.flatMap { Self(rawValue: String($0)) }
    }

    func options(for role: RouteRole) -> [RoleRouteConfiguration] {
        RouteCatalog.options(for: role).filter { Self.forRoute($0) == self }
    }

    /// The runtime consumes one ordered provider chain for planning and observation.
    /// A quick choice replaces that chain; per-role customization remains available.
    @MainActor
    static func select(_ option: RoleRouteConfiguration, in model: FirstRunSetupModel) {
        if Self.forRoute(option) == .fake {
            model.applyPreset(.safeOfflineBaseline)
            return
        }
        for role: RouteRole in [.planning, .vision, .verification] {
            let match = RouteCatalog.options(for: role).first { $0.providerSpec == option.providerSpec }
            model.selectRoute(match ?? option, for: role)
        }
    }
}

struct SetupAgentPage: View {
    @ObservedObject var model: FirstRunSetupModel

    private var planning: RoleRouteConfiguration {
        model.roleRoutes[.planning] ?? RouteCatalog.unconfigured(for: .planning)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 12) {
                Picker("Provider", selection: Binding(
                    get: { SetupAgentProvider.forRoute(planning) },
                    set: { provider in
                        if let route = provider?.options(for: .planning).first {
                            SetupAgentProvider.select(route, in: model)
                        }
                    }
                )) {
                    if SetupAgentProvider.forRoute(planning) == nil {
                        Text(planning.providerSpec.isEmpty ? "Choose a provider" : "Custom").tag(nil as SetupAgentProvider?)
                    }
                    ForEach(SetupAgentProvider.allCases) { provider in
                        Text(provider.title).tag(Optional(provider))
                    }
                }
                .labelsHidden()
                .accessibilityLabel("Provider")
                .frame(width: 125)

                modelControl
            }

            Text(routeNote)
                .font(.callout.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if planning.ownership == .builtInOffline {
                SetupRowCard {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Other ways to use Canopy").font(.headline)
                        Label("Choose Ollama or LM Studio above to use a model you run on this Mac.", systemImage: "desktopcomputer")
                        Label("For a cloud model, choose a provider and add your API key. Review sharing and costs next.", systemImage: "cloud")
                    }
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.vertical, 6)
                }
                .padding(.vertical, 6)
            }

            if let account = planning.keyEnvVar {
                SetupAgentKeyEditor(account: account, model: model)
                    .id(account)
            }

            DisclosureGroup("Advanced routing") {
                advancedOptions.padding(.top, 8)
            }
            .font(.callout)
        }
        .controlSize(.regular)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var modelControl: some View {
        let options = SetupAgentProvider.forRoute(planning)?.options(for: .planning) ?? []
        if options.count > 1 {
            Picker("Model", selection: Binding(
                get: { planning.providerSpec },
                set: { spec in
                    if let option = options.first(where: { $0.providerSpec == spec }) {
                        SetupAgentProvider.select(option, in: model)
                    }
                }
            )) {
                if !options.contains(where: { $0.providerSpec == planning.providerSpec }) {
                    Text(planning.modelID).tag(planning.providerSpec)
                }
                ForEach(options, id: \.providerSpec) { option in
                    Text(option.modelID).tag(option.providerSpec)
                }
            }
            .labelsHidden()
            .accessibilityLabel("Model")
            .frame(maxWidth: .infinity)
        } else {
            Text(planning.modelID.isEmpty ? "Choose a model" : planning.ownership == .builtInOffline ? "Offline practice" : planning.modelID)
                .font(.body.monospaced())
                .lineLimit(1)
                .textSelection(.enabled)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
                .overlay {
                    RoundedRectangle(cornerRadius: 6).strokeBorder(.primary.opacity(0.10))
                }
                .accessibilityLabel("Model")
                .accessibilityValue(planning.modelID)
        }
    }

    private var routeNote: String {
        if planning.ownership == .builtInOffline {
            return "Demo uses scripted replies. You can practice offline without an API key."
        }
        if planning.providerSpec.isEmpty {
            return "Choose the agent that will plan your requests."
        }
        if planning.isRemoteDestination && model.noRemoteSharing {
            return "This model requires cloud sharing. Review recipients on the next page."
        }
        if planning.readiness.status == .blocked {
            return planning.readiness.reason
        }
        return planning.isRemoteDestination
            ? "Configured for API use. The connection and key will be tested when you run a task."
            : "Uses the model on its local server. Start the server and load this model before running a task."
    }

    private var advancedOptions: some View {
        VStack(alignment: .leading, spacing: 9) {
            Picker("Integration", selection: Binding(
                get: { model.integrationMode },
                set: { model.integrationMode = $0 }
            )) {
                ForEach(BrainIntegrationMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            Text(model.integrationMode.summary)
                .font(.caption)
                .foregroundStyle(.secondary)

            Menu("Apply preset") {
                ForEach(RoutePreset.allCases) { preset in
                    Button(preset.rawValue) {
                        model.applyPreset(preset)
                        if preset == .geminiWithLocalFallback {
                            model.selectRoute(RouteCatalog.ollamaQwenVL(for: .verification), for: .verification)
                        }
                    }
                }
            }

            Text("The managed brain builds its fallback order from Planning, Vision and Verification, skipping duplicates.")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(RouteRole.allCases) { role in
                if let route = model.roleRoutes[role] {
                    roleControl(route)
                }
            }

            DisclosureGroup("Other Keychain credentials") {
                Picker("Keychain account", selection: Binding(
                    get: { model.keyEnvName },
                    set: { model.keyEnvName = $0 }
                )) {
                    ForEach(BrainProcessManager.knownKeyEnvVars, id: \.self) { account in
                        Text(account).tag(account)
                    }
                }
                SetupAgentKeyEditor(account: model.keyEnvName, model: model)
                    .id(model.keyEnvName)
            }
        }
    }

    private func roleControl(_ route: RoleRouteConfiguration) -> some View {
        let options = RouteCatalog.options(for: route.role)
        return VStack(alignment: .leading, spacing: 4) {
            Picker(route.role.title, selection: Binding(
                get: { route.providerSpec },
                set: { spec in
                    if let option = options.first(where: { $0.providerSpec == spec }) {
                        model.selectRoute(option, for: route.role)
                    }
                }
            )) {
                if !options.contains(where: { $0.providerSpec == route.providerSpec }) {
                    Text(route.displayName).tag(route.providerSpec)
                }
                ForEach(options, id: \.providerSpec) { option in
                    Text(option.displayName).tag(option.providerSpec)
                }
            }
            if route.role == .transcription {
                Text("This route is a preflight preference. The running brain uses its speech configuration.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(route.readiness.reason)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !route.providerSpec.isEmpty {
                Text("\(route.endpoint) · \(route.costBasis.summary)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private struct SetupAgentKeyEditor: View {
    let account: String
    @ObservedObject var model: FirstRunSetupModel
    @SetupState private var draft = ""
    @SetupState private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                SecureField("API key", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(account) API key")
                Button("Save Key") { save() }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text(status ?? "Saves to your login Keychain. The selected API receives the key when Canopy uses it.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onDisappear { draft = "" }
    }

    private func save() {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        model.keyEnvName = account
        model.apiKeyInput = value
        model.saveAPIKey()
        if model.apiKeyInput.isEmpty {
            status = "Saved in Keychain. Provider verification is pending."
            draft = ""
        } else {
            status = "Could not save to Keychain. Try again."
        }
        model.apiKeyInput = ""
        model.keySavedNotice = ""
    }
}
