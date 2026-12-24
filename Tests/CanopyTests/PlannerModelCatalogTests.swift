import Testing
@testable import Canopy

@MainActor
struct PlannerModelCatalogTests {
    @Test func catalogShowsClaudePolicyAndRefusesUnverifiedPlans() throws {
        let catalog = PlannerModelCatalog()
        let claude = try #require(catalog.providers.first { $0.id == "claude-code" })
        #expect(!claude.canSignIn)
        #expect(claude.models.isEmpty)
        let policy = try #require(catalog.status(for: claude.id))
        #expect(policy.contains("Anthropic"))
        #expect(policy.contains("API key"))
        #expect(policy.contains("MCP"))

        let grok = try #require(catalog.providers.first { $0.id == "grok-acp" })
        #expect(!grok.canSignIn)
        #expect(grok.models.isEmpty)
        #expect(grok.unavailableReason != nil)
        #expect(catalog.providers.allSatisfy { !$0.canSignIn })
        let codex = try #require(catalog.providers.first { $0.id == "codex-app-server" })
        #expect(codex.unavailableReason?.contains("extra requests") == true)
    }
}
