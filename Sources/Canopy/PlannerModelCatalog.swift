import CanopyBrainClient
import Combine
import Foundation

struct PlannerCatalogModel: Identifiable {
    let selection: PlannerModelSelection
    let title: String
    let isSelectable: Bool
    var allowsProviderManagedBilling = false
    var id: PlannerModelSelection { selection }
}

struct PlannerCatalogProvider: Identifiable {
    let id: String
    let title: String
    let isLocal: Bool
    let canSignIn: Bool
    var models: [PlannerCatalogModel] = []
    var unavailableReason: String? = nil
}

@MainActor
final class PlannerModelCatalog: ObservableObject {
    static let subscriptionProviders: [PlannerCatalogProvider] = [
        .init(id: "codex-app-server", title: "Codex", isLocal: false, canSignIn: true),
        .init(id: "antigravity-acp", title: "Antigravity", isLocal: false, canSignIn: false, unavailableReason: "Canopy can’t confirm that Antigravity’s tools are off."),
        .init(id: "grok-acp", title: "Grok", isLocal: false, canSignIn: false, unavailableReason: "Canopy can’t confirm that Grok’s tools are off."),
        .init(
            id: "claude-code", title: "Claude Code", isLocal: false, canSignIn: false,
            unavailableReason: "Subscription unavailable under Anthropic’s policy. Use a Claude Console API key in Settings, or connect Claude Code as an external agent over MCP."
        ),
    ]

    /// The plan a saved or typed route belongs to, under either of its names.
    static func provider(for routeID: String) -> PlannerCatalogProvider? {
        let id = ModelAccountCheck.canonicalRoute(routeID)
        return subscriptionProviders.first { $0.id == id }
    }

    @Published private(set) var reports: [String: PlannerProviderReport] = [:]
    @Published private(set) var loggingIn: Set<String> = []
    @Published private(set) var errors: [String: String] = [:]
    @Published private(set) var isRefreshing = false

    var providers: [PlannerCatalogProvider] {
        Self.subscriptionProviders.map { item in
            var provider = item
            if item.canSignIn, let report = reports[item.id] {
                var seen = Set<String>()
                provider.models = report.models.compactMap { model in
                    guard seen.insert(model.id).inserted, !model.id.isEmpty,
                          !model.id.contains(","), !model.id.contains(where: \.isNewline) else { return nil }
                    return PlannerCatalogModel(
                        selection: .init(routeID: item.id, modelID: model.id),
                        title: model.id,
                        isSelectable: report.code == "ok" && report.quotaAvailable == true
                            && report.noPaidFallback && model.capabilities.contains("text"),
                        allowsProviderManagedBilling: report.providerManagedEligible == true
                            && report.quotaAvailable == true && model.capabilities.contains("text")
                    )
                }
            }
            return provider
        }
    }

    func status(for id: String) -> String? {
        let id = ModelAccountCheck.canonicalRoute(id)
        if let reason = Self.provider(for: id)?.unavailableReason {
            return reason
        }
        if loggingIn.contains(id) { return "Waiting for provider sign-in in your browser…" }
        if let error = errors[id] { return error }
        guard let report = reports[id] else { return "Refresh to check sign-in and model availability." }
        return switch report.code {
        case "ok": "Included usage verified"
        case "auth_required": "Sign in to see available models."
        case "signed_in": "Signed in. Refresh to check included usage."
        case "quota_exhausted": "Included usage is exhausted."
        case "quota_unknown", "billing_unverified": "Included usage or paid overages could not be verified."
        case "tools_unverified" where id == ModelAccountCheck.codex.rawValue:
            "This Codex or macOS version hasn’t passed Canopy’s safety checks."
        case "tools_unverified": "\(Self.provider(for: id)?.title ?? "This provider") cannot verify that tools are disabled."
        case "timeout": "Provider check timed out. Try again."
        case "unsupported": "This provider does not support this operation."
        default: "Provider status unavailable."
        }
    }

    func refresh(repoRoot: URL) async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        await withTaskGroup(of: Void.self) { group in
            for item in Self.subscriptionProviders where item.canSignIn && !loggingIn.contains(item.id) {
                group.addTask { await self.check(item.id, repoRoot: repoRoot) }
            }
        }
    }

    func login(_ id: String, repoRoot: URL) async {
        let id = ModelAccountCheck.canonicalRoute(id)
        guard !isRefreshing, Self.provider(for: id)?.canSignIn == true,
              loggingIn.insert(id).inserted else { return }
        defer { loggingIn.remove(id) }
        errors[id] = nil
        do {
            if id == ModelAccountCheck.codex.rawValue {
                try await CodexSignIn().run(root: repoRoot)
                await check(id, repoRoot: repoRoot)
                return
            }
            let report = try await PlannerProviderUtility.run(.login, routeID: id, repoRoot: repoRoot)
            reports[id] = report
            if report.code == "signed_in" {
                await check(id, repoRoot: repoRoot)
            } else {
                errors[id] = report.problem ?? "Provider sign-in did not complete. Try again."
            }
        } catch let error as CodexDevice.Failure {
            errors[id] = error.message
        } catch {
            errors[id] = "Could not start provider sign-in. Check that Canopy Brain and the provider are installed."
        }
    }

    private func check(_ id: String, repoRoot: URL) async {
        errors[id] = nil
        do {
            reports[id] = try await PlannerProviderUtility.run(.status, routeID: id, repoRoot: repoRoot)
        } catch {
            reports[id] = nil
            errors[id] = "Could not refresh provider status. Check that Canopy Brain and the provider are installed."
        }
    }
}
