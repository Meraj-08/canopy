import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct PlannerModelCatalogTests {
    @Test func catalogExplainsClaudeIsolationAndOmitsSignIn() throws {
        let catalog = PlannerModelCatalog()
        let claude = try #require(catalog.providers.first { $0.id == "claude-code" })
        #expect(!claude.canSignIn)
        #expect(claude.models.isEmpty)
        let policy = try #require(catalog.status(for: claude.id))
        #expect(policy.contains("only Canopy tools"))
        #expect(policy.contains("Anthropic"))
        #expect(policy.contains("API key"))
        #expect(policy.contains("MCP"))

        let grok = try #require(catalog.providers.first { $0.id == "grok-acp" })
        #expect(!grok.canSignIn)
        #expect(grok.models.isEmpty)
        #expect(grok.unavailableReason != nil)
        #expect(catalog.providers.filter(\.canSignIn).map(\.id) == ["codex-app-server", "antigravity-acp"])
    }

    @Test(arguments: ["codex-app-server", "codex-acp", " Codex-ACP "])
    func everyCodexNameIsTheSamePlanEverywhere(route: String) throws {
        let catalog = PlannerModelCatalog()
        #expect(PlannerModelCatalog.provider(for: route)?.id == "codex-app-server")
        #expect(PlannerModelCatalog.subscriptionProviders.filter { $0.title == "Codex" }.count == 1)
        #expect(catalog.status(for: route) == catalog.status(for: "codex-app-server"))
        #expect(ModelAccountCheck(route: route) == .codex)

        let model = try #require(PlannerModelSelection(providerSpec: route + ":chat"))
        #expect(PanelSessionFacts.place(providerSpec: model.providerSpec) == .company("OpenAI"))
        #expect(ModelIdentity(model).company == "OpenAI")
        #expect(ModelIdentity.isPlan(model))
        #expect(MenuBarRecipientDisclosure.resolvePlannerRecipient(
            integrationMode: .canopyUsesPlanner, connectionState: .disconnected, isRunning: false,
            plannerModelStatus: nil, preferredPlannerModel: model, providerChain: "") == .codex)

        let domain = "PlannerModelCatalogTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let preferences = Preferences(defaults: defaults)
        #expect(preferences.update {
            $0.localOnly = false
            $0.subscriptionAllowCloud = true
            $0.preferredPlannerModel = model.providerSpec
        })
        #expect(preferences.value.plannerRoutes.companies == ["OpenAI"])
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, preferences: preferences)
        // Missing this once meant a plan could skip the plan consent check.
        #expect(session.isSubscriptionModel(model) && session.isSupportedSubscriptionModel(model))
        for name in ["codex-app-server", "codex-acp"] {
            #expect(session.isSelectedPlannerModel(.init(routeID: name, modelID: "chat")))
            #expect(!session.isSelectedPlannerModel(.init(routeID: name, modelID: "other")))
        }
        #expect(!session.isSelectedPlannerModel(.init(routeID: "openai", modelID: "chat")))
        let snapshot = CanopyDiagnosticsModel.snapshot(
            liveSession: session, defaults: defaults,
            permissions: PermissionSnapshot(screenRecording: false, accessibility: false, microphone: false, inputMonitoring: false))
        #expect(snapshot.plannerRecipient == .codex)
    }

    @Test func otherRoutesKeepTheirCompany() {
        #expect(PlannerModelCatalog.provider(for: "openai") == nil)
        #expect(ModelAccountCheck(route: "claude-code") == nil)
        for plan in ModelAccountCheck.all {
            // Grok sign-in stays off until its terms and tool lockdown are confirmed.
            #expect(PlannerModelCatalog.provider(for: plan.rawValue)?.canSignIn == (plan != .grok))
            #expect(ModelAccountCheck(company: plan.recipient) == plan)
        }
    }
}
