import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@Suite("Production E2E evidence")
struct ProductionE2ETests {
    @Test func realEvidenceRequiresEveryIndependentSignal() {
        var evidence = completeEvidence()
        #expect(evidence.provesRealEndToEnd)
        evidence.fixtureSignals = ["simulated-audio"]
        #expect(!evidence.provesRealEndToEnd)
        evidence = completeEvidence()
        evidence.realScreenFrameCaptured = false
        #expect(!evidence.provesRealEndToEnd)
        evidence = completeEvidence()
        evidence.provenance = "fixture"
        #expect(!evidence.provesRealEndToEnd)
        evidence = completeEvidence()
        evidence.appBundleID = nil
        #expect(!evidence.provesRealEndToEnd)
        evidence = completeEvidence()
        evidence.modelTurnObserved = false
        #expect(!evidence.provesRealEndToEnd)
        evidence = completeEvidence()
        evidence.inputMonitoringPermission = false
        #expect(!evidence.provesRealEndToEnd)
        evidence = completeEvidence()
        evidence.microphoneDriver = "offline-submitted"
        #expect(!evidence.provesRealEndToEnd)
        evidence = completeEvidence()
        evidence.screenDriver = "unknown"
        #expect(!evidence.provesRealEndToEnd)
    }

    @Test func configurationRequiresMarkedIsolatedWorkspace() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "canopy-e2e-test-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let run = UUID()
        let config = ProductionE2EConfiguration(
            schemaVersion: 1, runID: run, workspace: root.path,
            evidencePath: root.appending(path: "evidence.json").path,
            expectedTargetBundle: "com.apple.TextEdit", disposableToken: "Canopy1234",
            operatorPresent: true, preflightOnly: false, timeoutSeconds: 60
        )
        #expect(throws: ProductionE2EError.self) { try config.validate() }
        try run.uuidString.lowercased().write(
            to: root.appending(path: ".canopy-production-e2e"), atomically: true, encoding: .utf8
        )
        #expect(throws: ProductionE2EError.self) { try config.validate() }
        try "Disposable target".write(
            to: root.appending(path: "target.txt"), atomically: true, encoding: .utf8
        )
        try config.validate()

        let symlinkedRoot = URL(fileURLWithPath: "/tmp").appending(path: root.lastPathComponent)
        if symlinkedRoot.resolvingSymlinksInPath() == root.resolvingSymlinksInPath() {
            let throughSymlink = ProductionE2EConfiguration(
                schemaVersion: 1, runID: run, workspace: symlinkedRoot.path,
                evidencePath: symlinkedRoot.appending(path: "evidence.json").path,
                expectedTargetBundle: "com.apple.TextEdit", disposableToken: "Canopy1234",
                operatorPresent: true, preflightOnly: false, timeoutSeconds: 60
            )
            try throughSymlink.validate()
        }
    }

    @Test func observedProductionDriversSurviveTeardown() {
        var evidence = pendingEvidence()
        evidence.observeRuntime(
            microphoneActive: true, microphoneDriver: "av-audio-engine",
            screenFrameAvailable: true, screenDriver: "screen-capture-kit",
            detectedFixtureSignals: []
        )
        #expect(evidence.realMicrophoneStarted)
        #expect(evidence.realScreenFrameCaptured)
        #expect(evidence.provenance == "production-real")

        evidence.observeRuntime(
            microphoneActive: false, microphoneDriver: "unknown",
            screenFrameAvailable: false, screenDriver: nil,
            detectedFixtureSignals: []
        )
        #expect(evidence.microphoneDriver == "av-audio-engine")
        #expect(evidence.screenDriver == "screen-capture-kit")
        #expect(evidence.provenance == "production-real")

        evidence.observeRuntime(
            microphoneActive: false, microphoneDriver: "unknown",
            screenFrameAvailable: true, screenDriver: "injected-window-facts",
            detectedFixtureSignals: []
        )
        #expect(evidence.screenDriver == "screen-capture-kit")
        #expect(evidence.fixtureSignals == ["screen-driver:injected-window-facts"])
        #expect(evidence.provenance == "fixture")
    }

    @Test func streamingFlagWithoutRealDriverDoesNotProveMicrophoneStart() {
        var evidence = pendingEvidence()
        evidence.observeRuntime(
            microphoneActive: true, microphoneDriver: "unknown",
            screenFrameAvailable: false, screenDriver: nil,
            detectedFixtureSignals: []
        )
        #expect(!evidence.realMicrophoneStarted)
        #expect(evidence.provenance == "unknown")

        evidence.observeRuntime(
            microphoneActive: false, microphoneDriver: "unknown",
            screenFrameAvailable: false, screenDriver: nil,
            detectedFixtureSignals: []
        )
        #expect(!evidence.realMicrophoneStarted)
        #expect(evidence.microphoneDriver == "not-started")
        #expect(evidence.provenance == "unknown")

        evidence.observeRuntime(
            microphoneActive: true, microphoneDriver: "offline-submitted",
            screenFrameAvailable: false, screenDriver: nil,
            detectedFixtureSignals: []
        )
        #expect(!evidence.realMicrophoneStarted)
        #expect(evidence.fixtureSignals == ["microphone-driver:offline-submitted"])
        #expect(evidence.provenance == "fixture")

        evidence.observeRuntime(
            microphoneActive: true, microphoneDriver: "av-audio-engine",
            screenFrameAvailable: true, screenDriver: "screen-capture-kit",
            detectedFixtureSignals: []
        )
        #expect(evidence.fixtureSignals == ["microphone-driver:offline-submitted"])
        #expect(evidence.provenance == "fixture")
    }

    @Test func modelTurnRequiresSuccessfulUnblockedCompletion() {
        #expect(ProductionE2EEvidence.completedModelTurn(
            usedModel: true, state: .ended(.reply("Done")), blocker: nil
        ))
        #expect(ProductionE2EEvidence.completedModelTurn(
            usedModel: true, state: .ended(.checked("Verified")), blocker: nil
        ))

        let failures: [(TaskState, Blocker?)] = [
            (.ended(.reply("No model")), .noModel),
            (.ended(.reply("Retired")), .modelRetired("Retired model")),
            (.ended(.stopped), nil),
            (.ended(.notPossible("Could not complete")), nil),
            (.ended(.mayHaveChanged), nil),
            (.ended(.partly), nil),
            (.ended(.sentNotChecked), nil),
            (.ended(.question("Which one?")), nil),
            (.ended(.takenOver), nil),
            (.ended(.paused(until: Date(timeIntervalSince1970: 1))), nil),
            (.ended(.needsWholeRequest(pending: "finish this")), nil),
            (.working, nil),
        ]
        for (state, blocker) in failures {
            #expect(!ProductionE2EEvidence.completedModelTurn(
                usedModel: true, state: state, blocker: blocker
            ))
        }
        #expect(!ProductionE2EEvidence.completedModelTurn(
            usedModel: false, state: .ended(.reply("Done")), blocker: nil
        ))
    }

    @Test func turnEvidenceRequiresAdmittedTokenConfiguredModelAndSameTurnSuccess() throws {
        let configured = try #require(PlannerModelSelection(providerSpec: "ollama:qwen3:8b"))
        let fallback = try #require(PlannerModelSelection(providerSpec: "lmstudio:qwen3:8b"))
        var tracker = ProductionE2ETurnTracker(disposableToken: "CanopyToken", expectedPlanner: configured)
        let first = UUID(), second = UUID(), third = UUID(), typed = UUID()

        tracker.observe(.plannerActive(turnID: first, model: configured))
        tracker.observe(.taskEnded(turnID: first, successfulModelTurn: true))
        #expect(!tracker.modelTurnObserved)

        tracker.observe(.admittedVoice(turnID: first, text: "describe this window"))
        tracker.observe(.plannerActive(turnID: first, model: configured))
        tracker.observe(.taskEnded(turnID: first, successfulModelTurn: true))
        #expect(!tracker.disposableTokenObserved)
        #expect(!tracker.modelTurnObserved)

        tracker.observe(.admittedVoice(turnID: second, text: "include canopytoken"))
        tracker.observe(.plannerActive(turnID: second, model: fallback))
        tracker.observe(.taskEnded(turnID: second, successfulModelTurn: true))
        #expect(!tracker.disposableTokenObserved)
        #expect(tracker.actualPlanner == nil)
        #expect(!tracker.configuredPlannerObserved)
        #expect(!tracker.modelTurnObserved)

        tracker.observe(.admittedVoice(turnID: third, text: "include CanopyToken"))
        tracker.observe(.plannerActive(turnID: third, model: configured))
        tracker.observe(.taskEnded(turnID: third, successfulModelTurn: false))
        tracker.observe(.plannerActive(turnID: typed, model: configured))
        tracker.observe(.taskEnded(turnID: typed, successfulModelTurn: true))
        #expect(tracker.pendingTurnID == nil)
        #expect(!tracker.disposableTokenObserved)
        #expect(!tracker.configuredPlannerObserved)
        #expect(!tracker.modelTurnObserved)

        tracker.observe(.admittedVoice(turnID: third, text: "include CanopyToken"))
        tracker.observe(.plannerActive(turnID: typed, model: configured))
        tracker.observe(.taskEnded(turnID: typed, successfulModelTurn: true))
        #expect(!tracker.configuredPlannerObserved)
        #expect(!tracker.modelTurnObserved)
        tracker.observe(.plannerActive(turnID: third, model: configured))
        #expect(tracker.configuredPlannerObserved)
        tracker.observe(.taskEnded(turnID: third, successfulModelTurn: true))
        #expect(tracker.modelTurnObserved)
    }

    private func pendingEvidence() -> ProductionE2EEvidence {
        var evidence = completeEvidence()
        evidence.outcome = .blocked
        evidence.provenance = "unknown"
        evidence.microphoneDriver = "not-started"
        evidence.screenDriver = "not-started"
        evidence.realMicrophoneStarted = false
        evidence.realScreenFrameCaptured = false
        return evidence
    }

    private func completeEvidence() -> ProductionE2EEvidence {
        ProductionE2EEvidence(
            runID: UUID(), outcome: .passed, provenance: "production-real", blocker: nil,
            appBundleID: "dev.canopy.Canopy", appExecutable: "Canopy", targetBundle: "com.apple.TextEdit",
            plannerRoute: "ollama", plannerModel: "ollama:test", plannerIsLocalNoCost: true, microphonePermission: true,
            screenPermission: true, accessibilityPermission: true, inputMonitoringPermission: true,
            operatorPresent: true, microphoneDriver: "av-audio-engine", screenDriver: "screen-capture-kit",
            realMicrophoneStarted: true, realScreenFrameCaptured: true,
            disposableTokenObserved: true, configuredPlannerObserved: true, modelTurnObserved: true,
            fixtureSignals: [], startedAt: .now, finishedAt: .now
        )
    }
}
