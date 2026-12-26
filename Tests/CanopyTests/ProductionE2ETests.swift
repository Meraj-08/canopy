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

    private func completeEvidence() -> ProductionE2EEvidence {
        ProductionE2EEvidence(
            runID: UUID(), outcome: .passed, provenance: "production-real", blocker: nil,
            appBundleID: "dev.canopy.Canopy", appExecutable: "Canopy", targetBundle: "com.apple.TextEdit",
            plannerRoute: "ollama", plannerIsLocalNoCost: true, microphonePermission: true,
            screenPermission: true, accessibilityPermission: true, inputMonitoringPermission: true,
            operatorPresent: true, microphoneDriver: "av-audio-engine", screenDriver: "screen-capture-kit",
            realMicrophoneStarted: true, realScreenFrameCaptured: true,
            disposableTokenObserved: true, configuredPlannerObserved: true, modelTurnObserved: true,
            fixtureSignals: [], startedAt: .now, finishedAt: .now
        )
    }
}
