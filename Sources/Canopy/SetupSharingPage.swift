import CanopyBrainClient
import Foundation
import SwiftUI

/// The ordered entries passed to the managed brain. Per-role fallback metadata
/// is advisory; only specs present in this chain are runtime candidates.
struct SetupSharingDestinations {
    let chain: [String]
    let remoteRoutes: [RoleRouteConfiguration]

    @MainActor
    init(model: FirstRunSetupModel) {
        chain = model.legacyProviderChainString.split(separator: ",").map(String.init)
        let roles: [RouteRole] = [.planning, .vision, .verification]
        let routes = roles.compactMap { model.roleRoutes[$0] }
        remoteRoutes = chain.compactMap { spec in
            routes.first { $0.providerSpec == spec && $0.isRemoteDestination }
        }
    }

    var modelNames: [String] {
        chain.map { spec in
            if spec == "fake:demo" { return "Demo on this Mac" }
            guard let route = RouteCatalog.options(for: .planning).first(where: { $0.providerSpec == spec }),
                  let provider = SetupAgentProvider.forRoute(route) else { return spec }
            return "\(provider.title) · \(route.modelID)"
        }
    }

    var remoteRecipients: [String] {
        var result: [String] = []
        for recipient in remoteRoutes.flatMap(Self.recipients(for:)) {
            if !result.contains(recipient) { result.append(recipient) }
        }
        return result
    }

    private static func recipients(for route: RoleRouteConfiguration) -> [String] {
        switch SetupAgentProvider.forRoute(route) {
        case .gemini: ["Google (Gemini)"]
        case .openrouter:
            if route.modelID.hasPrefix("openai/") {
                ["OpenRouter", "OpenAI (selected model)", "OpenRouter’s upstream hosting providers"]
            } else {
                ["OpenRouter", "OpenRouter’s upstream hosting providers"]
            }
        case .openai: ["OpenAI"]
        case .anthropic: ["Anthropic"]
        default: [URLComponents(string: route.endpoint)?.host ?? route.displayName]
        }
    }
}

struct SetupSharingPage: View {
    @ObservedObject var model: FirstRunSetupModel

    var body: some View {
        let destinations = SetupSharingDestinations(model: model)
        VStack(alignment: .leading, spacing: 12) {
            Text(disclosure(destinations))
                .font(.system(.title3, weight: .medium))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.accentColor)
                        .frame(width: 4)
                        .padding(.vertical, 12)
                        .accessibilityHidden(true)
                }

            VStack(alignment: .leading, spacing: 3) {
                Text(destinations.chain.count > 1 ? "Models in order" : "Model")
                    .font(.caption.weight(.semibold))
                Text(destinations.modelNames.joined(separator: " → "))
                    .font(.callout)
                    .textSelection(.enabled)
            }
            .accessibilityElement(children: .combine)

            Text(voiceDisclosure)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Picker("Sharing", selection: Binding(
                get: { model.noRemoteSharing },
                set: { model.noRemoteSharing = $0 }
            )) {
                Text("On this Mac").tag(true)
                Text("Allow cloud models").tag(false)
            }
            .pickerStyle(.segmented)
            .accessibilityHint("Cloud use also requires a configured route and its runtime checks.")

            DisclosureGroup("Connection and budget") {
                connectionDetails(destinations)
                    .padding(.top, 8)
            }
            .font(.callout)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var voiceDisclosure: String {
        let input = "If you use voice, your model can receive a written transcript."
        if model.noRemoteSharing {
            return "\(input) Cloud transcription is off."
        }
        return "\(input) Speech recognition is local by default. If you configure OpenAI speech, OpenAI can receive microphone audio."
    }

    private func disclosure(_ destinations: SetupSharingDestinations) -> String {
        let scope = "If you enable them, requests can include images of approved windows and redacted app text."
        let external = model.integrationMode == .externalAgentUsesCanopy
            ? " An external agent can receive task context through Canopy. Its provider is configured outside setup."
            : ""
        if !destinations.remoteRecipients.isEmpty {
            let recipients = destinations.remoteRecipients.formatted(.list(type: .and))
            return "When you run a task, requests can go to \(recipients). \(scope)\(external)"
        }
        if model.noRemoteSharing {
            return "Canopy keeps model requests on this Mac. \(scope)\(external)"
        }
        return "Your selected models run on this Mac. \(scope)\(external)"
    }

    private func connectionDetails(_ destinations: SetupSharingDestinations) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(destinations.chain.joined(separator: " → ")).font(.caption.monospaced()).textSelection(.enabled)
            Label(model.handshakeState.summary, systemImage: "arrow.triangle.2.circlepath")

            ForEach(destinations.remoteRoutes, id: \.providerSpec) { route in
                Text("\(route.endpoint) · \(route.readiness.reason)")
                    .fixedSize(horizontal: false, vertical: true)
                if let note = route.aggregatorRoutingNote {
                    Text(note).fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("An externally started brain and a planner override in the app can use different routes.")
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Slider(value: Binding(
                    get: { model.maxSpendUSD },
                    set: { model.maxSpendUSD = $0 }
                ), in: 0.25...max(20, model.maxSpendUSD), step: 0.25) {
                    Text("Session budget")
                }
                Text(model.maxSpendUSD, format: .currency(code: "USD"))
                    .monospacedDigit()
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
