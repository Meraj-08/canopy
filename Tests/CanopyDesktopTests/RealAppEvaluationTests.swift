import Foundation
import Testing
@testable import CanopyDesktop

@MainActor
struct RealAppEvaluationTests {
    private func temporaryParent() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("canopy-eval-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    @Test func refusedPermissionBlocksBeforeCreatingFixturesOrOpeningApp() async throws {
        let parent = try temporaryParent()
        defer { try? FileManager.default.removeItem(at: parent) }

        let runner = RealAppEvaluationRunner()
        let refusedEnv = RealAppEnvironment(
            permissions: RealAppPermissionSnapshot(accessibility: false),
            installedBundles: [MacApp.textEdit.bundle]
        )
        let report = await runner.run(mode: .dryRun, environment: refusedEnv, workspaceParent: parent)

        #expect(report.schema == RealAppEvaluationReport.schemaVersion)
        #expect(report.poolingPolicy == RealAppEvaluationReport.policy)
        #expect(!report.liveAuthorized)
        #expect(report.outcomes.blocked.total == 3)
        #expect(report.outcomes.blocked.blockedByPermission == 3)
        #expect(report.outcomes.blocked.actionsAttempted == 0)
        #expect(report.outcomes.simulated.total == 0)
        #expect(report.outcomes.live.total == 0)
        #expect(report.outcomes.live.status == "not_authorized")
        #expect(report.trials.allSatisfy { $0.outcomeBucket == .blocked && $0.missingPermissions == [.accessibility] })
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    @Test func liveModeWithoutOptInOrWithFixtureSignalsOrConflictsBlocksCleanly() async throws {
        let parent = try temporaryParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let runner = RealAppEvaluationRunner()

        // 1. Live without opt-in -> blocked_opt_in
        let noOptIn = RealAppEnvironment(
            permissions: RealAppPermissionSnapshot(accessibility: true),
            installedBundles: [MacApp.textEdit.bundle],
            liveOptIn: false
        )
        let r1 = await runner.run(mode: .live, environment: noOptIn, workspaceParent: parent)
        #expect(r1.outcomes.blocked.blockedByOptIn == 3)
        #expect(r1.outcomes.live.total == 0)
        #expect(!r1.liveAuthorized)

        // 2. Live with opt-in but fixture signals present -> blocked_untrusted
        let fixtureSignalEnv = RealAppEnvironment(
            permissions: RealAppPermissionSnapshot(accessibility: true),
            installedBundles: [MacApp.textEdit.bundle],
            liveOptIn: true,
            liveAuthorizationToken: "test-auth",
            fixtureSignals: ["environment:XCTestConfigurationFilePath"]
        )
        let r2 = await runner.run(mode: .live, environment: fixtureSignalEnv, workspaceParent: parent)
        #expect(r2.outcomes.blocked.blockedByEnvironment == 3)
        #expect(r2.outcomes.live.total == 0)
        #expect(!r2.liveAuthorized)

        // 3. Live with opt-in and clean signals but conflicting TextEdit instance -> blocked_environment
        let conflictEnv = RealAppEnvironment(
            permissions: RealAppPermissionSnapshot(accessibility: true),
            installedBundles: [MacApp.textEdit.bundle],
            runningInstanceCounts: [MacApp.textEdit.bundle: 1],
            liveOptIn: true,
            liveAuthorizationToken: "test-auth",
            fixtureSignals: []
        )
        let r3 = await runner.run(mode: .live, environment: conflictEnv, workspaceParent: parent)
        #expect(r3.outcomes.blocked.blockedByEnvironment == 3)
        #expect(r3.outcomes.live.total == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    @Test func isolationRefreshesBetweenTrialsAndImmediatelyBeforeOpen() async throws {
        var count = 0
        var opens = 0
        let adapter = TextEditEvaluationAdapter(runningCountNow: { count })
        let env = RealAppEnvironment(
            permissions: .init(accessibility: true), liveOptIn: true, liveAuthorizationToken: "offline"
        )
        let scenarios = adapter.scenarios
        let first = adapter.preflight(scenario: scenarios[0], mode: .live, environment: env)
        #expect(first.ready)
        try await adapter.openIfIsolated { opens += 1; count = 1 }
        let next = adapter.preflight(scenario: scenarios[1], mode: .live, environment: env)
        #expect(!next.ready)
        #expect(next.conflictingInstances == 1)

        // An unrelated launch can also occur after a clean trial preflight.
        count = 0
        let clean = adapter.preflight(scenario: scenarios[1], mode: .live, environment: env)
        #expect(clean.ready)
        let parent = try temporaryParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let sibling = parent.appendingPathComponent("unrelated.txt")
        try Data("untouched".utf8).write(to: sibling)
        let workspace = try ScopedDisposableWorkspace(
            parent: parent, runID: UUID(), scenarioID: scenarios[1].id,
            appID: adapter.appID, decoyText: scenarios[1].decoyText
        )
        count = 1
        do {
            try await adapter.openIfIsolated { opens += 1 }
            Issue.record("Expected isolation conflict")
        } catch is TextEditEvaluationAdapter.IsolationConflict {}
        #expect(opens == 1)
        let (intact, unexpected, cleanup) = workspace.captureFailureAndCleanup(allowedDraftFilename: nil)
        #expect(intact)
        #expect(unexpected.isEmpty)
        #expect(cleanup.verified)
        #expect(try Data(contentsOf: sibling) == Data("untouched".utf8))
        #expect(count == 1)
    }

    @Test func fixtureWriteFailuresReportActualResidue() async throws {
        let scenario = TextEditEvaluationAdapter.defaultScenarios[0]
        let environment = RealAppEnvironment(permissions: .init(accessibility: true))
        for stage in [ScopedDisposableWorkspace.Operation.marker, .decoy, .draft] {
            for refuseCleanup in [false, true] {
                let parent = try temporaryParent()
                defer { try? FileManager.default.removeItem(at: parent) }
                let sibling = parent.appendingPathComponent("sibling")
                try Data("keep".utf8).write(to: sibling)
                let adapter = TextEditEvaluationAdapter(fixtureCheckpoint: { operation, url in
                    if stage == .draft && operation == .draft {
                        // Force DocumentSession.prepare to encounter a non-directory.
                        try Data("collision".utf8).write(to: url.appendingPathComponent("Canopy"))
                    } else if operation == stage || (operation == .cleanup && refuseCleanup) {
                        throw CocoaError(.fileWriteOutOfSpace)
                    }
                })
                let trial = await adapter.evaluate(scenario: scenario, mode: .dryRun,
                    environment: environment, workspaceParent: parent, runID: UUID())
                #expect(!trial.passed)
                #expect(trial.metrics.actionsAttempted == 0)
                #expect(trial.cleanup.attempted)
                #expect(trial.cleanup.verified == !refuseCleanup)
                let contents = try FileManager.default.contentsOfDirectory(atPath: parent.path)
                #expect(contents.filter { $0 != "sibling" } == trial.cleanup.leftoverPaths)
                #expect(contents.count == (refuseCleanup ? 2 : 1))
                #expect(try Data(contentsOf: sibling) == Data("keep".utf8))
            }
        }
    }

    @Test func existingFixtureIsNeverRolledBack() throws {
        let parent = try temporaryParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let id = UUID()
        func create() throws -> ScopedDisposableWorkspace {
            try ScopedDisposableWorkspace(parent: parent, runID: id, scenarioID: "collision",
                                          appID: "textedit", decoyText: "keep")
        }
        let existing = try create()
        #expect(throws: ScopedWorkspaceError.nonEmptyDirectory) { try create() }
        #expect(existing.verifyMarker())
        #expect(existing.isDecoyIntact())
        let moved = parent.appendingPathComponent("original")
        try FileManager.default.moveItem(at: existing.rootURL, to: moved)
        try FileManager.default.copyItem(at: moved, to: existing.rootURL)
        #expect(existing.verifyMarker())
        #expect(!existing.cleanupAndVerify().verified)
        #expect(existing.isDecoyIntact())
    }

    @Test func dryRunVerifiesScopedFixturesIndependentDiskReadbackAndZeroLeftoverCleanup() async throws {
        let parent = try temporaryParent()
        defer { try? FileManager.default.removeItem(at: parent) }

        let runner = RealAppEvaluationRunner()
        let env = RealAppEnvironment(
            permissions: RealAppPermissionSnapshot(accessibility: true),
            installedBundles: [MacApp.textEdit.bundle]
        )
        let report = await runner.run(mode: .dryRun, environment: env, workspaceParent: parent)

        #expect(report.outcomes.simulated.total == 3)
        #expect(report.outcomes.simulated.dryRunVerified == 3)
        #expect(report.outcomes.simulated.failed == 0)
        #expect(report.outcomes.simulated.wrongTargetCount == 0)
        #expect(report.outcomes.simulated.duplicateCount == 0)
        #expect(report.outcomes.simulated.falseCompletionCount == 0)
        #expect(report.outcomes.simulated.actionsAttempted == 0)
        #expect(report.outcomes.simulated.cleanupVerifiedCount == 3)
        #expect(report.outcomes.simulated.cleanupFailedCount == 0)
        #expect(report.outcomes.blocked.total == 0)
        #expect(report.outcomes.live.total == 0)
        #expect(report.outcomes.live.status == "not_authorized")

        // Latency recorded with real monotonic samples and no nil totalMs
        #expect(report.outcomes.simulated.latencyMs.totalMs.sampleCount == 3)
        #expect(report.outcomes.simulated.latencyMs.totalMs.missingCount == 0)
        #expect(report.outcomes.simulated.latencyMs.totalMs.p50Ms != nil)
        #expect(report.outcomes.simulated.latencyMs.cleanupMs.sampleCount == 3)

        // Verify snake_case JSON wire compatibility with Python release_benchmark real-app-score
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        let jsonData = try encoder.encode(report)
        let jsonObject = try #require(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])
        #expect(jsonObject["schema"] as? String == RealAppEvaluationReport.schemaVersion)
        #expect(jsonObject["pooling_policy"] as? String == RealAppEvaluationReport.policy)
        let outcomesObj = try #require(jsonObject["outcomes"] as? [String: Any])
        let simObj = try #require(outcomesObj["simulated"] as? [String: Any])
        let latObj = try #require(simObj["latency_ms"] as? [String: Any])
        let totalLat = try #require(latObj["total_ms"] as? [String: Any])
        #expect(totalLat["sample_count"] as? Int == 3)
        #expect(totalLat["p50_ms"] != nil)

        // Independent check: parent directory is completely empty after cleanup
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    @Test func simulatedFaultsDetectWrongTargetDuplicatesFalseCompletionAndTrustLoss() async throws {
        let parent = try temporaryParent()
        defer { try? FileManager.default.removeItem(at: parent) }

        let scenarios: [RealAppScenario] = [
            RealAppScenario(id: "s.pass", appID: "textedit", bundleID: MacApp.textEdit.bundle,
                            title: "Pass", payloadText: "Exact pass\n", requiredPermissions: [.accessibility]),
            RealAppScenario(id: "s.decoy", appID: "textedit", bundleID: MacApp.textEdit.bundle,
                            title: "Wrong target decoy", payloadText: "Draft\n", requiredPermissions: [.accessibility]),
            RealAppScenario(id: "s.stray", appID: "textedit", bundleID: MacApp.textEdit.bundle,
                            title: "Wrong target stray", payloadText: "Draft\n", requiredPermissions: [.accessibility]),
            RealAppScenario(id: "s.wrong_editor", appID: "textedit", bundleID: MacApp.textEdit.bundle,
                            title: "Wrong TextEdit instance", payloadText: "Draft\n", requiredPermissions: [.accessibility]),
            RealAppScenario(id: "s.duplicate", appID: "textedit", bundleID: MacApp.textEdit.bundle,
                            title: "Duplicate write", payloadText: "Draft\n", requiredPermissions: [.accessibility]),
            RealAppScenario(id: "s.false_completion", appID: "textedit", bundleID: MacApp.textEdit.bundle,
                            title: "False completion disk only", payloadText: "Draft\n", requiredPermissions: [.accessibility]),
            RealAppScenario(id: "s.trust_loss", appID: "textedit", bundleID: MacApp.textEdit.bundle,
                            title: "Mid-run trust loss", payloadText: "Draft\n", requiredPermissions: [.accessibility]),
        ]
        let hooks: [String: TextEditSimulationHooks] = [
            "s.pass": TextEditSimulationHooks(claimedCompleted: true, simulatedOutcome: .editorExact, simulatedVerified: true),
            "s.decoy": TextEditSimulationHooks(claimedCompleted: true, simulatedOutcome: .editorExact, simulatedVerified: true, corruptDecoy: true),
            "s.stray": TextEditSimulationHooks(claimedCompleted: true, simulatedOutcome: .editorExact, simulatedVerified: true, createStrayFile: true),
            "s.wrong_editor": TextEditSimulationHooks(claimedCompleted: true, simulatedOutcome: .beforeReadback(.differentTextEdit), simulatedVerified: false),
            "s.duplicate": TextEditSimulationHooks(claimedCompleted: true, simulatedOutcome: .editorExact, simulatedVerified: true, attemptDuplicateDelivery: true),
            "s.false_completion": TextEditSimulationHooks(claimedCompleted: true, simulatedOutcome: .diskAndForegroundOnly, simulatedVerified: true),
            "s.trust_loss": TextEditSimulationHooks(claimedCompleted: false, simulatedOutcome: .editorExact, simulatedVerified: true, dropTrustBeforeVerify: true),
        ]
        let adapter = TextEditEvaluationAdapter(scenarios: scenarios, simulationHooksByScenario: hooks)
        let runner = RealAppEvaluationRunner(adapters: [adapter])
        let env = RealAppEnvironment(
            permissions: RealAppPermissionSnapshot(accessibility: true),
            installedBundles: [MacApp.textEdit.bundle]
        )

        let report = await runner.run(mode: .simulated, environment: env, workspaceParent: parent)
        if ProcessInfo.processInfo.environment["CANOPY_EMIT_SIMULATED_FAULTS"] == "1" {
            let encoder = JSONEncoder()
            encoder.keyEncodingStrategy = .convertToSnakeCase
            let payload = try String(decoding: encoder.encode(report), as: UTF8.self)
            print("REAL_APP_EVAL \(payload)")
        }
        let byID = Dictionary(uniqueKeysWithValues: report.trials.map { ($0.scenarioID, $0) })

        #expect(byID["s.pass"]?.passed == true)
        #expect(byID["s.decoy"]?.passed == false && byID["s.decoy"]?.metrics.wrongTargetCount == 1)
        #expect(byID["s.decoy"]?.metrics.falseCompletionCount == 1)
        #expect(byID["s.stray"]?.passed == false && byID["s.stray"]?.metrics.wrongTargetCount == 1)
        #expect(byID["s.wrong_editor"]?.passed == false && byID["s.wrong_editor"]?.metrics.wrongTargetCount == 1)
        #expect(byID["s.duplicate"]?.passed == false && byID["s.duplicate"]?.metrics.duplicateCount == 1)
        #expect(byID["s.false_completion"]?.passed == false && byID["s.false_completion"]?.metrics.falseCompletionCount == 1)
        #expect(byID["s.trust_loss"]?.outcomeBucket == .simulated)
        #expect(byID["s.trust_loss"]?.verdict == "fail")
        #expect(byID["s.trust_loss"]?.metrics.actionsAttempted == 1)
        #expect(report.outcomes.simulated.total == 7)
        #expect(report.outcomes.simulated.passed == 1)
        #expect(report.outcomes.simulated.failed == 6)
        #expect(report.outcomes.blocked.total == 0)
        #expect(report.outcomes.live.total == 0)
        #expect(try FileManager.default.contentsOfDirectory(atPath: parent.path).isEmpty)
    }

    @Test func trustLossBlocksOnlyBeforeAnOpenAttempt() async throws {
        var opens = 0
        let result = try await ExactDraftRunner().runWithTelemetry(
            trusted: { true }, prepare: {},
            open: { opens += 1; throw ExactDraftRunner.Refusal.untrusted },
            verify: { (false, nil) }
        )
        #expect(!result.succeeded)
        #expect(result.refusal == .untrusted)
        #expect(opens == 1)
        #expect(TextEditEvaluationAdapter.executionBucket(
            mode: .live, refusal: result.refusal, openCalls: opens
        ) == .live)
        #expect(TextEditEvaluationAdapter.executionBucket(
            mode: .live, refusal: .untrusted, openCalls: 0
        ) == .blocked)
    }

    @Test func latencySummaryPreservesMissingValuesAsNil() {
        let empty = RealAppLatencySummary.compute([nil, nil])
        #expect(empty.sampleCount == 0 && empty.missingCount == 2)
        #expect(empty.p50Ms == nil && empty.p95Ms == nil && empty.maxMs == nil)

        let mixed = RealAppLatencySummary.compute([10.0, nil, 50.0, 20.0, 40.0, 30.0])
        #expect(mixed.sampleCount == 5 && mixed.missingCount == 1)
        #expect(mixed.p50Ms == 30.0 && mixed.p95Ms == 50.0 && mixed.maxMs == 50.0)
    }

    @Test func runnerSupportsExpansionWithAdditionalAppAdapters() async throws {
        @MainActor
        final class PreviewStubAdapter: RealAppEvaluationAdapter {
            let appID = "preview"
            let displayName = "Preview"
            let bundleID = MacApp.preview.bundle
            let requiredPermissions: [RealAppPermission] = [.accessibility, .screenRecording]
            let scenarios = [
                RealAppScenario(
                    id: "preview.readback_check",
                    appID: "preview",
                    bundleID: MacApp.preview.bundle,
                    title: "Preview readback preflight check",
                    payloadText: "Preview stub",
                    requiredPermissions: [.accessibility, .screenRecording]
                ),
            ]

            func preflight(scenario: RealAppScenario, mode: RealAppExecutionMode, environment: RealAppEnvironment) -> RealAppPreflightResult {
                let missing = environment.permissions.missing(from: scenario.requiredPermissions)
                return RealAppPreflightResult(
                    ready: missing.isEmpty && environment.installedBundles.contains(bundleID),
                    missingPermissions: missing,
                    blockers: missing.isEmpty ? [] : ["Missing permissions"],
                    appInstalled: environment.installedBundles.contains(bundleID),
                    conflictingInstances: 0,
                    liveOptInGranted: false,
                    preflightMs: 0.1
                )
            }

            func evaluate(scenario: RealAppScenario, mode: RealAppExecutionMode, environment: RealAppEnvironment, workspaceParent: URL, runID: UUID) async -> RealAppTrialResult {
                let pf = preflight(scenario: scenario, mode: mode, environment: environment)
                let blocked = !pf.ready
                return RealAppTrialResult(
                    runID: runID.uuidString, scenarioID: scenario.id, appID: appID, bundleID: bundleID,
                    executionMode: mode, outcomeBucket: blocked ? .blocked : .simulated,
                    verdict: blocked ? "blocked_permission" : "dry_run_verified",
                    passed: !blocked, claimedCompleted: false, independentlyVerified: !blocked,
                    blockerReason: blocked ? "Missing screen_recording" : nil,
                    missingPermissions: pf.missingPermissions, preflight: pf,
                    readback: RealAppReadbackEvidence(diskMatches: blocked ? nil : true, decoyIntact: blocked ? nil : true, unexpectedFiles: [], editorOutcome: nil, exactEditorVerified: nil, readbackMs: nil),
                    cleanup: RealAppCleanupVerification(attempted: false, verified: true, leftoverPaths: [], decoyIntactBeforeCleanup: nil, cleanupMs: nil),
                    metrics: RealAppTrialMetrics(wrongTargetCount: 0, duplicateCount: 0, falseCompletionCount: 0, actionsAttempted: 0, preflightMs: pf.preflightMs, fixtureSetupMs: nil, executionMs: nil, readbackMs: nil, cleanupMs: nil, totalMs: 0.2),
                    deliverySummary: nil, fixtureSignals: environment.fixtureSignals
                )
            }
        }

        let parent = try temporaryParent()
        defer { try? FileManager.default.removeItem(at: parent) }

        let runner = RealAppEvaluationRunner()
        runner.register(PreviewStubAdapter())
        #expect(runner.registeredAppIDs == ["textedit", "preview"])

        // Accessibility granted, Screen Recording refused: TextEdit dry-run passes in simulated, Preview blocks in blocked!
        let env = RealAppEnvironment(
            permissions: RealAppPermissionSnapshot(accessibility: true, screenRecording: false),
            installedBundles: [MacApp.textEdit.bundle, MacApp.preview.bundle]
        )
        let report = await runner.run(mode: .dryRun, environment: env, workspaceParent: parent)
        #expect(report.registeredApps == ["textedit", "preview"])
        #expect(report.outcomes.simulated.dryRunVerified == 3)
        #expect(report.outcomes.blocked.blockedByPermission == 1)
        #expect(report.outcomes.live.total == 0)
    }
}

@MainActor
struct RealAppEvaluationBridgeTests {
    static func bridgeEnvironment(
        mode: RealAppExecutionMode,
        permissions: RealAppPermissionSnapshot,
        snapshot: () -> RealAppEnvironment
    ) -> RealAppEnvironment {
        guard mode == .live else {
            return RealAppEnvironment(permissions: permissions,
                                      fixtureSignals: RealAppEnvironment.detectedEnvironmentFixtureSignals())
        }
        let observed = snapshot()
        let actual = observed.permissions
        return RealAppEnvironment(
            permissions: RealAppPermissionSnapshot(
                accessibility: permissions.accessibility && actual.accessibility,
                screenRecording: permissions.screenRecording && actual.screenRecording,
                inputMonitoring: permissions.inputMonitoring && actual.inputMonitoring,
                automation: permissions.automation && actual.automation
            ),
            installedBundles: observed.installedBundles,
            runningInstanceCounts: observed.runningInstanceCounts,
            liveOptIn: observed.liveOptIn,
            liveAuthorizationToken: observed.liveAuthorizationToken,
            fixtureSignals: observed.fixtureSignals
        )
    }

    @Test func isolationUsesObservedStateOnlyForLive() {
        let granted = RealAppPermissionSnapshot(accessibility: true)
        let observed = RealAppEnvironment(permissions: granted, installedBundles: [],
                                          runningInstanceCounts: [MacApp.textEdit.bundle: 2])
        let live = Self.bridgeEnvironment(mode: .live, permissions: granted) { observed }
        #expect(live == observed)
        let denied = Self.bridgeEnvironment(mode: .live, permissions: .init(accessibility: false)) { observed }
        #expect(!denied.permissions.accessibility)
        let dry = Self.bridgeEnvironment(mode: .dryRun, permissions: granted) {
            Issue.record("Dry run queried host state")
            return observed
        }
        #expect(dry.runningInstanceCounts.isEmpty)
    }

    @Test func replayProbeRequiresAnAlreadyAttemptedRunner() async throws {
        let fresh = ExactDraftRunner()
        let premature = await fresh.refusesReplayWithoutCallbacks()
        #expect(!premature)
        let runner = ExactDraftRunner()
        try await runner.run(trusted: { true }, prepare: {}, open: {}, pause: { _ in },
                             verify: { (true, .editorExact) })
        let refused = await runner.refusesReplayWithoutCallbacks()
        #expect(refused)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_REAL_APP_EVAL_BRIDGE"] == "1"))
    func emitBridgeReport() async throws {
        let env = ProcessInfo.processInfo.environment
        let rawMode = env["CANOPY_REAL_APP_EVAL_MODE"] ?? "dry_run"
        let mode = RealAppExecutionMode(rawValue: rawMode) ?? .dryRun
        var perms = RealAppPermissionSnapshot(accessibility: false)
        if let rawPerms = env["CANOPY_REAL_APP_EVAL_PERMS"],
           let data = rawPerms.data(using: .utf8) {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            if let decoded = try? decoder.decode(RealAppPermissionSnapshot.self, from: data) {
                perms = decoded
            }
        }
        let appIDs = env["CANOPY_REAL_APP_EVAL_APPS"]?.split(separator: ",").map(String.init)
        let scenarioIDs = env["CANOPY_REAL_APP_EVAL_SCENARIOS"].map { Set($0.split(separator: ",").map(String.init)) }
        let liveOptIn = env["CANOPY_REAL_APP_EVAL_LIVE"] == "1"
        let token = env["CANOPY_REAL_APP_EVAL_TOKEN"]

        let evalEnv = Self.bridgeEnvironment(mode: mode, permissions: perms) {
            RealAppEnvironment.currentReadOnly(liveOptIn: liveOptIn, liveAuthorizationToken: token)
        }
        let report = await RealAppEvaluationRunner().run(
            mode: mode,
            appIDs: appIDs,
            scenarioIDs: scenarioIDs,
            environment: evalEnv
        )
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        let payload = try String(decoding: encoder.encode(report), as: UTF8.self)
        print("REAL_APP_EVAL \(payload)")
    }
}
