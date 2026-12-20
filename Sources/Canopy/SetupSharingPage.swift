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
                Text(destinations.chain.count > 1 ? "Planner and fallbacks, in order" : "Planner")
                    .font(.caption.weight(.semibold))
                Text(destinations.chain.joined(separator: " → "))
                    .font(.caption.monospaced())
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
                Text("Allow cloud routes").tag(false)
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
        let input = "Voice is input only. A transcript can go to the planner as request text."
        if model.noRemoteSharing {
            return "\(input) The managed brain blocks cloud transcription in local-only mode."
        }
        return "\(input) Speech recognition is local by default. If the brain is explicitly configured for OpenAI speech, microphone audio can go to OpenAI."
    }

    private func disclosure(_ destinations: SetupSharingDestinations) -> String {
        let scope = "Task requests can include approved-window images and redacted app text when those inputs are enabled."
        let external = model.integrationMode == .externalAgentUsesCanopy
            ? " An external agent can receive task context through Canopy. Its provider is configured outside setup."
            : ""
        if !destinations.remoteRecipients.isEmpty {
            let recipients = destinations.remoteRecipients.formatted(.list(type: .and))
            return "When you run a task, requests can go to \(recipients). \(scope)\(external)"
        }
        if model.noRemoteSharing {
            return "Canopy’s managed brain blocks remote routes in local-only mode. \(scope)\(external)"
        }
        return "The configured planner chain has no cloud destinations. \(scope)\(external)"
    }

    private func connectionDetails(_ destinations: SetupSharingDestinations) -> some View {
        VStack(alignment: .leading, spacing: 7) {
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
