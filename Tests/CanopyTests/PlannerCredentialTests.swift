import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct PlannerCredentialTests {
    @Test func externalModeAndCredentialChangesCannotReusePlanner() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set("openai:old", forKey: "canopy.providerChain")
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(inMemory: true))
        #expect(session.launchChain(integration: .externalAgentUsesCanopy, selected: nil).isEmpty)
        #expect(session.launchChain(integration: .canopyUsesPlanner, selected: nil) == "openai:old")
        session.external = true
        #expect(session.launchChain(integration: .canopyUsesPlanner, selected: ["gemini:chat"]).isEmpty)
        session.external = false
        let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: .temporaryDirectory, providerChain: "openai:old")
        #expect(!session.needsManagedLaunch(running: true, active: plan, requested: plan))
        let pending = Task<Void, Error> { try await Task.sleep(for: .seconds(10)) }
        defer { pending.cancel() }
        session.connectionAttempt = pending
        session.plannerPrivacyChanged()
        #expect(pending.isCancelled && session.connectionAttempt == nil)
        session.plannerPrivacyChanged()
        await session.credentialShutdown?.value
        #expect(session.needsManagedLaunch(running: true, active: plan, requested: plan))
        #expect(await session.processManager.activePlan == nil)
    }
}
