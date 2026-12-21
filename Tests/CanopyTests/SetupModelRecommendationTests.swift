import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

struct SetupModelRecommendationTests {
    @Test func offlineBaselineRecommendedWhenNoLocalRuntimeOrSharing() {
        let evidence = SetupLocalEvidence(
            installedRuntimes: [],
            storedKeyEnvVars: ["GEMINI_API_KEY"],
            physicalMemoryBytes: 16 * 1_073_741_824,
            measurements: [:]
        )

        let result = SetupModelRecommendationEngine.recommend(
            currentRoute: RouteCatalog.unconfigured(for: .planning),
            noRemoteSharing: true,
            evidence: evidence
        )

        #expect(result.primary.route.providerSpec == "fake:demo")
        #expect(result.primary.status == .readyOffline)
        #expect(!result.respectsSavedChoice)

        // Cloud key must remain blocked while local-only privacy setting is on.
        let gemini = result.alternatives.first { $0.route.providerSpec.hasPrefix("gemini:") }
        #expect(gemini?.status == .blockedByPrivacyPolicy)
        #expect(gemini?.reasons.contains(where: { $0.contains("sharing is off") }) == true)
    }

    @Test func installedLocalRuntimeRecommendedOverOfflineWithoutClaimingVerified() {
        let spec = RouteCatalog.ollamaQwenVL(for: .planning).providerSpec
        let evidence = SetupLocalEvidence(
            installedRuntimes: [.ollama],
            storedKeyEnvVars: [],
            physicalMemoryBytes: 24 * 1_073_741_824,
            measurements: [
                spec: LocalRouteMeasurement(
                    providerSpec: spec,
                    sampleCount: 3,
                    medianLatencyMs: 920,
                    successRate: 1.0
                ),
            ]
        )

        let result = SetupModelRecommendationEngine.recommend(
            currentRoute: RouteCatalog.fakeDemo(for: .planning),
            noRemoteSharing: true,
            evidence: evidence
        )

        #expect(result.primary.route.providerSpec == spec)
        #expect(result.primary.status == .localRuntimeInstalled)
        #expect(result.primary.status.badge.contains("unverified"))
        #expect(result.primary.measuredSummary?.contains("920 ms median") == true)
        #expect(result.primary.guidance.contains("Start Ollama"))
    }

    @Test func cloudKeyPresenceNeverClaimsAccountVerifiedAndRespectsSavedChoice() {
        let evidence = SetupLocalEvidence(
            installedRuntimes: [],
            storedKeyEnvVars: ["OPENAI_API_KEY"],
            physicalMemoryBytes: 8 * 1_073_741_824,
            measurements: [:]
        )
        let saved = RouteCatalog.anthropicClaude(for: .planning)

        let result = SetupModelRecommendationEngine.recommend(
            currentRoute: saved,
            noRemoteSharing: false,
            evidence: evidence
        )

        #expect(result.respectsSavedChoice)
        #expect(result.primary.route.providerSpec.hasPrefix("openai:"))
        #expect(result.primary.status == .keyStoredUnverified)
        #expect(result.primary.reasons.contains(where: { $0.contains("NOT verified") }))
        #expect(!result.primary.status.badge.lowercased().contains("account verified"))

        let missing = result.alternatives.first { $0.route.providerSpec.hasPrefix("anthropic:") }
        #expect(missing?.status == .missingAPIKey)
    }

    @Test func loadMeasurementsFailsSilentlyWhenMissingOrMalformed() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("canopy-rec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        #expect(SetupLocalEvidence.loadMeasurements(from: tmp.appendingPathComponent("absent.json")).isEmpty)

        let badURL = tmp.appendingPathComponent("bad.json")
        try Data("not-json".utf8).write(to: badURL)
        #expect(SetupLocalEvidence.loadMeasurements(from: badURL).isEmpty)

        let goodURL = tmp.appendingPathComponent("good.json")
        let records = [
            LocalRouteMeasurement(providerSpec: "ollama:qwen2.5vl:7b", sampleCount: 4, medianLatencyMs: 1450, successRate: 0.75),
            LocalRouteMeasurement(providerSpec: "invalid:zero", sampleCount: 0, medianLatencyMs: 100, successRate: 1.0),
        ]
        try JSONEncoder().encode(records).write(to: goodURL)
        let loaded = SetupLocalEvidence.loadMeasurements(from: goodURL)
        #expect(loaded.count == 1)
        #expect(loaded["ollama:qwen2.5vl:7b"]?.summary == "1.5s median · 75% local pass · 4 local runs")
    }
}
