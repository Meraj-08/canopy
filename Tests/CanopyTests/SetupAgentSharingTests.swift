import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct SetupAgentSharingTests {
    private static let dependencies = FirstRunDependencies(permissionProvider: {
        PermissionSnapshot(screenRecording: false, accessibility: false, microphone: false, inputMonitoring: false)
    })

    @Test func modelChoiceReachesManagedLaunchPlan() throws {
        let suite = "SetupAgentSharingTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let secrets = InMemorySecretStore()
        let setup = FirstRunSetupModel(defaults: defaults, secretStore: secrets, dependencies: Self.dependencies)

        SetupAgentProvider.select(RouteCatalog.ollamaLlamaText(for: .planning), in: setup)
        setup.maxSpendUSD = 3.25
        setup.persist()

        let reopened = FirstRunSetupModel(defaults: defaults, secretStore: secrets, dependencies: Self.dependencies)
        #expect(reopened.roleRoutes[.planning]?.modelID == "llama3.2")
        #expect(reopened.legacyProviderChainString == "ollama:llama3.2")

        let plan = try BrainProcessManager.makeLaunchPlan(
            repoRoot: URL(fileURLWithPath: NSTemporaryDirectory()),
            providerChain: try #require(defaults.string(forKey: "canopy.providerChain")),
            maxSpendUSD: defaults.double(forKey: "canopy.maxSpendUSD"),
            localOnly: defaults.bool(forKey: "canopy.localOnly")
        )
        #expect(plan.providerChain == "ollama:llama3.2")
        #expect(plan.arguments.contains("ollama:llama3.2"))
        #expect(plan.maxSpendUSD == 3.25)
        #expect(plan.localOnly)
    }

    @Test func disclosureFollowsTheRuntimeChainAndSharingPolicy() throws {
        let suite = "SetupAgentSharingTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let setup = FirstRunSetupModel(
            defaults: defaults,
            secretStore: InMemorySecretStore(),
            dependencies: Self.dependencies
        )

        SetupAgentProvider.select(RouteCatalog.openRouterGPT41Mini(for: .planning), in: setup)
        setup.selectRoute(RouteCatalog.geminiFlash(for: .vision), for: .vision)
        setup.selectRoute(RouteCatalog.openAIWhisper(), for: .transcription)
        #expect(SetupSharingDestinations(model: setup).chain == ["fake:demo"])
        #expect(SetupSharingDestinations(model: setup).remoteRecipients.isEmpty)

        setup.noRemoteSharing = false
        let destinations = SetupSharingDestinations(model: setup)
        #expect(destinations.chain == ["openrouter:openai/gpt-4.1-mini", "gemini:gemini-2.5-flash"])
        #expect(destinations.remoteRecipients == [
            "OpenRouter", "OpenAI (selected model)", "OpenRouter’s upstream hosting providers", "Google (Gemini)",
        ])

        setup.selectRoute(RouteCatalog.ollamaQwenVL(for: .verification), for: .verification)
        #expect(SetupSharingDestinations(model: setup).chain.last == "ollama:qwen2.5-vl")

        SetupAgentProvider.select(RouteCatalog.fakeDemo(for: .planning), in: setup)
        #expect(setup.noRemoteSharing)
        #expect(SetupSharingDestinations(model: setup).chain == ["fake:demo"])
    }
}
