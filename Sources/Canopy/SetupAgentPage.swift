import CanopyBrainClient
import Foundation
import SwiftUI

enum SetupAgentProvider: String, CaseIterable, Identifiable {
    case direct, ollama, lmstudio, openai, anthropic, gemini, openrouter

    var id: Self { self }

    var title: String {
        switch self {
        case .direct: "No model"
        case .ollama: "Ollama"
        case .lmstudio: "LM Studio"
        case .openai: "OpenAI"
        case .anthropic: "Anthropic"
        case .gemini: "Gemini"
        case .openrouter: "OpenRouter"
        }
    }

    static func forRoute(_ route: RoleRouteConfiguration) -> Self? {
        if route.ownership == .builtInOffline { return .direct }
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
        if Self.forRoute(option) == .direct {
            model.applyPreset(.safeOfflineBaseline)
            return
        }
        for role: RouteRole in [.planning, .vision, .verification] {
            let match = RouteCatalog.options(for: role).first { $0.providerSpec == option.providerSpec }
            model.selectRoute(match ?? option, for: role)
        }
    }
}

enum SetupModelChoice: CaseIterable {
    case offline, local, cloud

    var title: String {
        switch self {
        case .offline: "Direct commands"
        case .local: "Local model"
        case .cloud: "Cloud provider"
        }
    }

    var icon: String {
        switch self {
        case .offline: "book.closed"
        case .local: "desktopcomputer"
        case .cloud: "cloud"
        }
    }

    var detail: String {
        switch self {
        case .offline: "Use direct commands on this Mac. Connect a model later in Settings."
        case .local: "Run a model on this Mac with Ollama or LM Studio."
        case .cloud: "Use your API key. Review sharing and costs next."
        }
    }

    var options: [RoleRouteConfiguration] {
        RouteCatalog.options(for: .planning).filter { route in
            guard let provider = SetupAgentProvider.forRoute(route) else { return false }
            switch self {
            case .offline: return provider == .direct
            case .local: return provider != .direct && !route.isRemoteDestination
            case .cloud: return route.isRemoteDestination
            }
        }
    }

    static func modelName(_ route: RoleRouteConfiguration) -> String {
        guard let provider = SetupAgentProvider.forRoute(route) else { return route.displayName }
        return "\(provider.title) · \(route.modelID)"
    }

    static func matches(_ route: RoleRouteConfiguration, _ option: RoleRouteConfiguration) -> Bool {
        route.providerSpec == option.providerSpec && route.endpoint == option.endpoint
            && route.modelID == option.modelID && route.ownership == option.ownership
            && route.isRemoteDestination == option.isRemoteDestination
    }

    static func selected(for route: RoleRouteConfiguration) -> Self? {
        allCases.first { choice in choice.options.contains { matches(route, $0) } }
    }

    @MainActor static func choose(_ option: RoleRouteConfiguration, in model: FirstRunSetupModel) {
        if let current = model.roleRoutes[.planning], matches(current, option) { return }
        SetupAgentProvider.select(option, in: model)
    }
}

@MainActor
struct SetupModelBrowser {
    var browsing: SetupModelChoice?

    mutating func open(_ choice: SetupModelChoice, model: FirstRunSetupModel) {
        if choice == .offline {
            SetupModelChoice.choose(RouteCatalog.noModel(for: .planning), in: model)
            browsing = nil
        } else {
            browsing = choice
        }
    }

    mutating func select(_ spec: String, from choice: SetupModelChoice, model: FirstRunSetupModel) {
        guard let option = choice.options.first(where: { $0.providerSpec == spec }) else { return }
        SetupModelChoice.choose(option, in: model)
        browsing = nil
    }
}

struct SetupChoiceButton: View {
    let choice: SetupModelChoice
    @ObservedObject var model: FirstRunSetupModel
    @Binding var browser: SetupModelBrowser
    @Environment(\.colorScheme) private var scheme
    private var blue: Color { .canopySetupBlue(scheme) }
    private var planning: RoleRouteConfiguration {
        model.roleRoutes[.planning] ?? RouteCatalog.unconfigured(for: .planning)
    }
    private var selected: Bool { SetupModelChoice.selected(for: planning) == choice }

    func activate() {
        browser.open(choice, model: model)
    }

    var body: some View {
        Button { activate() } label: { label }
    }

    private var label: some View {
        HStack(spacing: 12) {
            Image(systemName: choice.icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(blue)
                .frame(width: 32, height: 32)
                .background(blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 9))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(choice.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(.primary)
                Text(selected && choice != .offline ? SetupModelChoice.modelName(planning) : choice.detail)
                    .font(.body).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            if selected {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(blue).font(.title3)
            }
            if !selected {
                Image(systemName: "circle").foregroundStyle(.secondary).font(.title3)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 11)
        .background(blue.opacity(selected ? 0.09 : browser.browsing == choice ? 0.05 : 0))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct SetupAgentPage: View {
    @SetupState private var browser = SetupModelBrowser()
    @SetupState private var savedKeyAccounts: Set<String> = []
    @ObservedObject var model: FirstRunSetupModel
    @Environment(\.colorScheme) private var scheme
    private var blue: Color { .canopySetupBlue(scheme) }
    private var planning: RoleRouteConfiguration {
        model.roleRoutes[.planning] ?? RouteCatalog.unconfigured(for: .planning)
    }

    var body: some View {
        let selected = SetupModelChoice.selected(for: planning)
        VStack(alignment: .leading, spacing: 12) {
            SetupRecommendationCard(model: model, browser: $browser, savedKeyAccounts: savedKeyAccounts)
            if selected == nil {
                Label(planning.providerSpec.isEmpty ? "No planning model selected" : "Custom model · \(planning.displayName)",
                      systemImage: "slider.horizontal.3")
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 0) {
                ForEach(SetupModelChoice.allCases, id: \.self) { choice in
                    if choice != .offline { Divider().padding(.leading, 56) }
                    SetupChoiceButton(choice: choice, model: model, browser: $browser)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("setup.choice.\(choice)")
                    .accessibilityHint(choice == .offline ? "Use direct commands" : "Shows models below. Choose one to switch.")
                }
            }
            .background(scheme == .dark ? Color.white.opacity(0.055) : .white)
            .clipShape(RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(blue.opacity(0.2)).allowsHitTesting(false))

            if let choice = browser.browsing ?? selected, choice != .offline {
                Picker("Provider and model", selection: Binding(
                    get: { selected == choice ? planning.providerSpec : "" },
                    set: { spec in browser.select(spec, from: choice, model: model) }
                )) {
                    if choice != selected {
                        Text(choice == .cloud ? "Choose a cloud model…" : "Choose a local model…").tag("")
                    }
                    ForEach(choice.options, id: \.providerSpec) { route in
                        Text(SetupModelChoice.modelName(route)).tag(route.providerSpec)
                    }
                }
                .accessibilityIdentifier("setup.model")
                if choice == selected {
                    Text(planning.isRemoteDestination
                         ? (model.noRemoteSharing ? "Cloud sharing is off. Review it on the next page." : "The key is checked when you run a task.")
                         : "Start your local server and load this model before running a task.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Your current choice stays in place until you pick a model.")
                        .foregroundStyle(.secondary)
                }
            }
            if let account = planning.keyEnvVar, browser.browsing == nil || browser.browsing == selected {
                SetupAgentKeyEditor(account: account, model: model) { savedAccount in
                    SetupSessionSavedKeys.record(savedAccount, for: model)
                    savedKeyAccounts.insert(savedAccount)
                }
                .id(account)
            }
            DisclosureGroup("Advanced routing") {
                advancedOptions.padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: planning.providerSpec) { _, _ in browser.browsing = nil }
        .onAppear {
            savedKeyAccounts = SetupSessionSavedKeys.accounts(for: model)
        }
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

            ForEach(RouteRole.allCases.filter { $0 != .transcription }) { role in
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
                SetupAgentKeyEditor(account: model.keyEnvName, model: model) { savedAccount in
                    SetupSessionSavedKeys.record(savedAccount, for: model)
                    savedKeyAccounts.insert(savedAccount)
                }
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

struct SetupAgentKeyEditor: View {
    static func title(for account: String) -> String {
        guard let route = SetupModelChoice.cloud.options.first(where: { $0.keyEnvVar == account }),
              let provider = SetupAgentProvider.forRoute(route) else { return account }
        return "\(provider.title) API key"
    }

    static func save(_ draft: String, account: String, model: FirstRunSetupModel) -> Bool {
        let value = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return false }
        model.keyEnvName = account
        model.apiKeyInput = value
        model.saveAPIKey()
        let saved = model.apiKeyInput.isEmpty
        model.apiKeyInput = ""
        model.keySavedNotice = ""
        return saved
    }

    let account: String
    @ObservedObject var model: FirstRunSetupModel
    var onKeySaved: ((String) -> Void)? = nil
    @SetupState private var draft = ""
    @SetupState private var status: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                SecureField(Self.title(for: account), text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel(Self.title(for: account))
                Button("Save Key") { save() }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            Text(status ?? "Save this key in your login Keychain.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onDisappear { draft = "" }
    }

    private func save() {
        if Self.save(draft, account: account, model: model) {
            status = "Saved in Keychain. Provider verification is pending."
            draft = ""
            onKeySaved?(account)
        } else {
            status = "Could not save to Keychain. Try again."
        }
    }
}
