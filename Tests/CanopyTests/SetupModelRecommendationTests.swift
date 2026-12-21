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

        let ollamaSpec = RouteCatalog.ollamaQwenVL(for: .planning).providerSpec
        let goodURL = tmp.appendingPathComponent("good.json")
        let records = [
            LocalRouteMeasurement(providerSpec: ollamaSpec, sampleCount: 4, medianLatencyMs: 1450, successRate: 0.75),
            LocalRouteMeasurement(providerSpec: "invalid:zero", sampleCount: 0, medianLatencyMs: 100, successRate: 1.0),
        ]
        try JSONEncoder().encode(records).write(to: goodURL)
        let loaded = SetupLocalEvidence.loadMeasurements(from: goodURL)
        #expect(loaded.count == 1)
        #expect(loaded[ollamaSpec]?.summary == "1.5s median · 75% local pass · 4 local runs")
    }

    @Test func invalidSuccessRateDoesNotAwardScoreBonusOrChangeWinner() {
        // Both local runtimes installed + 16 GB RAM: vision routes tie and LM Studio wins by providerSpec sort order.
        let ollamaSpec = RouteCatalog.ollamaQwenVL(for: .planning).providerSpec
        let localEvidence = SetupLocalEvidence(
            installedRuntimes: [.ollama, .lmstudio],
            storedKeyEnvVars: [],
            physicalMemoryBytes: 16 * 1_073_741_824,
            measurements: [
                ollamaSpec: LocalRouteMeasurement(
                    providerSpec: ollamaSpec,
                    sampleCount: 3,
                    medianLatencyMs: 500,
                    successRate: 2.0
                ),
            ]
        )
        let localResult = SetupModelRecommendationEngine.recommend(
            currentRoute: RouteCatalog.unconfigured(for: .planning),
            noRemoteSharing: true,
            evidence: localEvidence
        )
        #expect(localResult.primary.route.providerSpec == RouteCatalog.lmStudioQwenVL(for: .planning).providerSpec)
        let ollamaEntry = localResult.alternatives.first { $0.route.providerSpec == ollamaSpec }
        #expect(ollamaEntry?.measuredSummary?.contains("%") == false)
        #expect(ollamaEntry?.score == localResult.primary.score)

        // Cloud branch: invalid rates (>1, <0, NaN) must not award the +4 bonus.
        let openaiSpec = RouteCatalog.openAIGPT41Mini(for: .planning).providerSpec
        let geminiSpec = RouteCatalog.geminiFlash(for: .planning).providerSpec
        let cloudEvidence = SetupLocalEvidence(
            installedRuntimes: [],
            storedKeyEnvVars: ["OPENAI_API_KEY", "GEMINI_API_KEY"],
            physicalMemoryBytes: 16 * 1_073_741_824,
            measurements: [
                openaiSpec: LocalRouteMeasurement(
                    providerSpec: openaiSpec,
                    sampleCount: 5,
                    medianLatencyMs: 400,
                    successRate: 2.0
                ),
                geminiSpec: LocalRouteMeasurement(
                    providerSpec: geminiSpec,
                    sampleCount: 5,
                    medianLatencyMs: 400,
                    successRate: -0.5
                ),
            ]
        )
        let cloudResult = SetupModelRecommendationEngine.recommend(
            currentRoute: RouteCatalog.unconfigured(for: .planning),
            noRemoteSharing: false,
            evidence: cloudEvidence
        )
        let openai = cloudResult.allRanked.first { $0.route.providerSpec == openaiSpec }
        let gemini = cloudResult.allRanked.first { $0.route.providerSpec == geminiSpec }
        #expect(openai?.score == gemini?.score)
        #expect(LocalRouteMeasurement(providerSpec: "x", sampleCount: 1, medianLatencyMs: nil, successRate: .nan).validatedSuccessRate == nil)
    }

    @Test func defaultEvidenceCollectionMarksKeysUncheckedAndNeverClaimsMissing() {
        let evidence = SetupLocalEvidence.collect(
            fileExists: { _ in false },
            measurementsURL: nil
        )
        #expect(evidence.storedKeyEnvVars.isEmpty)
        #expect(!evidence.keyCheckPerformed)
        #expect(evidence.installedRuntimes.isEmpty)

        let geminiSpec = RouteCatalog.geminiFlash(for: .planning).providerSpec
        let unchecked = SetupModelRecommendationEngine.recommend(
            currentRoute: RouteCatalog.unconfigured(for: .planning),
            noRemoteSharing: false,
            evidence: evidence
        )
        #expect(unchecked.allRanked.first { $0.route.providerSpec == geminiSpec }?.status == .keyUnchecked)

        // When a key is saved during setup, it becomes keyStoredUnverified without reading Keychain.
        let withSaved = SetupLocalEvidence(
            installedRuntimes: [],
            storedKeyEnvVars: ["GEMINI_API_KEY"],
            physicalMemoryBytes: 16 * 1_073_741_824,
            measurements: [:],
            keyCheckPerformed: false
        )
        let savedResult = SetupModelRecommendationEngine.recommend(
            currentRoute: RouteCatalog.unconfigured(for: .planning),
            noRemoteSharing: false,
            evidence: withSaved
        )
        #expect(savedResult.primary.route.providerSpec == geminiSpec)
        #expect(savedResult.primary.status == .keyStoredUnverified)
    }

    @Test @MainActor func sessionSavedKeysPersistAcrossPageRecreationAndStayIsolated() {
        let suiteA = "canopy.setup.session.a.\(UUID().uuidString)"
        let suiteB = "canopy.setup.session.b.\(UUID().uuidString)"
        let defaultsA = UserDefaults(suiteName: suiteA)!
        let defaultsB = UserDefaults(suiteName: suiteB)!
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let modelA = FirstRunSetupModel(defaults: defaultsA, checkStoredKeys: false)
        let modelB = FirstRunSetupModel(defaults: defaultsB, checkStoredKeys: false)

        SetupSessionSavedKeys.record("GEMINI_API_KEY", for: modelA)
        #expect(SetupSessionSavedKeys.accounts(for: modelA) == ["GEMINI_API_KEY"])
        #expect(SetupSessionSavedKeys.accounts(for: modelB).isEmpty)

        // While cloud sharing is off, saved keys remain suppressed from recommendation.
        let blockedEvidence = SetupLocalEvidence(
            installedRuntimes: [],
            storedKeyEnvVars: SetupSessionSavedKeys.accounts(for: modelA),
            physicalMemoryBytes: 16 * 1_073_741_824,
            measurements: [:],
            keyCheckPerformed: false
        )
        let geminiSpec = RouteCatalog.geminiFlash(for: .planning).providerSpec
        let blocked = SetupModelRecommendationEngine.recommend(
            currentRoute: RouteCatalog.unconfigured(for: .planning),
            noRemoteSharing: true,
            evidence: blockedEvidence
        )
        #expect(blocked.allRanked.first { $0.route.providerSpec == geminiSpec }?.status == .blockedByPrivacyPolicy)
    }
}
