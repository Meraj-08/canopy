import Foundation
import Testing
@testable import CanopyBrainClient

struct BrainProcessReadinessTests {
    @Test func missingAndRemovedModelsLaunchDirectOnly() throws {
        let root = FileManager.default.temporaryDirectory
        for chain in ["", "fake:demo", "FAKE:demo,openai:backup"] {
            let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: root, providerChain: chain)
            #expect(plan.localOnly && plan.arguments.contains("--local-only"))
            #expect(plan.providerChain.isEmpty && !plan.arguments.contains("--provider"))
        }
        let local = try BrainProcessManager.makeLaunchPlan(repoRoot: root, providerChain: "ollama:local,fake:demo")
        #expect(local.providerChain == "ollama:local")
        #expect(local.arguments.contains("--provider"))
    }

    @Test func explicitEmptyRouteMustBeAcknowledged() throws {
        func validate(_ data: [String: Any]) throws {
            _ = try BrainConnection.validateRouteEcho(data: data, sessionID: "test",
                requestedMaxSpendUSD: nil, requestedLocalOnly: true, expectedRouteDigest: nil, expectedProviders: [])
        }
        try validate(["local_only": true, "providers": [String]()])
        #expect(throws: BrainProtocolError.self) { try validate(["local_only": true]) }
        #expect(throws: BrainRouteError.self) {
            try validate(["local_only": true, "providers": ["fake:demo"]])
        }
    }

    private func makeTempRepo(
        includeVenvPython: Bool = true,
        includeBrainInit: Bool = true,
        includeBrainCLI: Bool = true,
        includePyproject: Bool = true
    ) throws -> (root: URL, pythonPath: String) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("canopy-readiness-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        let brainPkg = root.appendingPathComponent("brain/src/canopy_brain")
        try fm.createDirectory(at: brainPkg, withIntermediateDirectories: true)
        if includeBrainInit {
            try Data("# init\n".utf8).write(to: brainPkg.appendingPathComponent("__init__.py"))
        }
        if includeBrainCLI {
            try Data("# cli\n".utf8).write(to: brainPkg.appendingPathComponent("cli.py"))
        }
        if includePyproject {
            try Data("[project]\nname = \"canopy-brain\"\n".utf8).write(to: root.appendingPathComponent("brain/pyproject.toml"))
        }

        let pyURL = root.appendingPathComponent(".venv/bin/python3")
        if includeVenvPython {
            try fm.createDirectory(at: pyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("#!/bin/sh\necho 3.11.13\n".utf8).write(to: pyURL)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: pyURL.path)
        }
        return (root, pyURL.path)
    }

    @Test func pythonVersionParsingAndSupportCheck() {
        #expect(BrainProcessManager.parsePythonVersion("Python 3.11.13")?.major == 3)
        #expect(BrainProcessManager.parsePythonVersion("Python 3.11.13")?.minor == 11)
        #expect(BrainProcessManager.parsePythonVersion("Python 3.11.13")?.patch == 13)
        #expect(BrainProcessManager.parsePythonVersion("3.13.7\n")?.minor == 13)
        #expect(BrainProcessManager.parsePythonVersion("3.9")?.patch == 0)
        #expect(BrainProcessManager.parsePythonVersion("not-a-version") == nil)
        #expect(BrainProcessManager.parsePythonVersion("") == nil)

        #expect(BrainProcessManager.isSupportedPythonVersion((3, 11, 0)))
        #expect(BrainProcessManager.isSupportedPythonVersion((3, 13, 7)))
        #expect(BrainProcessManager.isSupportedPythonVersion((4, 0, 0)))
        #expect(!BrainProcessManager.isSupportedPythonVersion((3, 10, 14)))
        #expect(!BrainProcessManager.isSupportedPythonVersion((3, 9, 6)))
    }

    @Test func makeLaunchPlanBracketsIPv6AndValidatesExplicitPython() throws {
        let fixture = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let ipv6Plan = try BrainProcessManager.makeLaunchPlan(
            repoRoot: fixture.root,
            host: "::1",
            port: 8765,
            pythonExecutable: fixture.pythonPath
        )
        #expect(ipv6Plan.websocketURL.absoluteString == "ws://[::1]:8765/v1/session")
        #expect(ipv6Plan.executablePath == fixture.pythonPath)
        #expect(ipv6Plan.arguments.first == "-m")
        #expect(ipv6Plan.isLoopbackHost)

        #expect(throws: BrainProcessError.nonLoopbackHost("192.168.1.5")) {
            _ = try BrainProcessManager.makeLaunchPlan(repoRoot: fixture.root, host: "192.168.1.5")
        }
        #expect(throws: BrainProcessError.executableNotFound("/nonexistent/python3")) {
            _ = try BrainProcessManager.makeLaunchPlan(
                repoRoot: fixture.root,
                pythonExecutable: "/nonexistent/python3"
            )
        }
    }

    @Test func readinessPassesForCleanVenvDeveloperIDAndValidToken() throws {
        let fixture = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: fixture.root)
        let token = BrainProcessManager.generateOwnerToken()
        let report = BrainProcessManager.validateLaunchPlanReadiness(
            plan,
            ownerToken: token,
            pythonVersionProbe: { _ in "3.11.13" },
            signingIdentity: "Developer ID Application: Example Org (TEAM123456)"
        )
        #expect(report.isReady)
        #expect(report.blockingChecks.isEmpty)
        #expect(report.warningChecks.isEmpty)
        #expect(report.pythonPath == fixture.pythonPath)
        #expect(report.pythonVersion == "3.11.13")
        #expect(!report.summary.contains(token))
    }

    @Test func readinessBlocksEnvFallbackOldPythonAndMissingPackage() throws {
        let fixture = try makeTempRepo(includeVenvPython: false, includeBrainCLI: false, includePyproject: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let fallbackPlan = try BrainProcessManager.makeLaunchPlan(repoRoot: fixture.root)
        #expect(fallbackPlan.executablePath == "/usr/bin/env")
        let fallbackReport = BrainProcessManager.validateLaunchPlanReadiness(
            fallbackPlan,
            ownerToken: BrainProcessManager.generateOwnerToken(),
            pythonVersionProbe: { _ in "3.13.0" }
        )
        #expect(!fallbackReport.isReady)
        let blockerIDs = Set(fallbackReport.blockingChecks.map(\.id))
        #expect(blockerIDs.contains("python_executable"))
        #expect(blockerIDs.contains("brain_package"))

        // Explicit Python binary with unsupported 3.9.6 version
        let oldPyFixture = try makeTempRepo(includeVenvPython: true, includePyproject: false)
        defer { try? FileManager.default.removeItem(at: oldPyFixture.root) }
        let oldPlan = try BrainProcessManager.makeLaunchPlan(repoRoot: oldPyFixture.root)
        let oldReport = BrainProcessManager.validateLaunchPlanReadiness(
            oldPlan,
            ownerToken: BrainProcessManager.generateOwnerToken(),
            pythonVersionProbe: { _ in "3.9.6" }
        )
        #expect(!oldReport.isReady)
        #expect(oldReport.blockingChecks.contains { $0.id == "python_version" })
        #expect(oldReport.warningChecks.contains { $0.id == "brain_pyproject" })

        // Unparseable probe output
        let brokenProbeReport = BrainProcessManager.validateLaunchPlanReadiness(
            oldPlan,
            ownerToken: BrainProcessManager.generateOwnerToken(),
            pythonVersionProbe: { _ in nil }
        )
        #expect(!brokenProbeReport.isReady)
        #expect(brokenProbeReport.blockingChecks.contains { $0.id == "python_version" })
    }

    @Test func readinessBlocksBadHostPortAndOwnerTokenAndRedactsToken() throws {
        let fixture = try makeTempRepo()
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let badPlan = BrainLaunchPlan(
            executablePath: fixture.pythonPath,
            arguments: ["-m", "canopy_brain.cli", "serve"],
            workingDirectory: fixture.root.path,
            host: "0.0.0.0",
            port: 80,
            providerChain: "",
            maxSpendUSD: 2.0,
            localOnly: false,
            logFilePath: fixture.root.appendingPathComponent("brain.log").path
        )
        let shortSecret = "too-short-secret"
        let report = BrainProcessManager.validateLaunchPlanReadiness(
            badPlan,
            ownerToken: shortSecret,
            pythonVersionProbe: { _ in "3.11.13" }
        )
        #expect(!report.isReady)
        let blockerIDs = Set(report.blockingChecks.map(\.id))
        #expect(blockerIDs.contains("loopback_host"))
        #expect(blockerIDs.contains("port"))
        #expect(blockerIDs.contains("owner_token"))
        #expect(!report.summary.contains(shortSecret))

        let nilTokenReport = BrainProcessManager.validateLaunchPlanReadiness(
            try BrainProcessManager.makeLaunchPlan(repoRoot: fixture.root),
            ownerToken: nil,
            pythonVersionProbe: { _ in "3.11.13" }
        )
        #expect(!nilTokenReport.isReady)
        #expect(nilTokenReport.blockingChecks.contains { $0.id == "owner_token" })
    }

    @Test func readinessWarnsOnAdHocSigningAndNonVenvPython() throws {
        let fixture = try makeTempRepo(includeVenvPython: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let externalPy = fixture.root.appendingPathComponent("custom-bin/python3")
        try FileManager.default.createDirectory(at: externalPy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\necho 3.12.2\n".utf8).write(to: externalPy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: externalPy.path)

        let plan = try BrainProcessManager.makeLaunchPlan(
            repoRoot: fixture.root,
            pythonExecutable: externalPy.path
        )
        let report = BrainProcessManager.validateLaunchPlanReadiness(
            plan,
            ownerToken: BrainProcessManager.generateOwnerToken(),
            pythonVersionProbe: { _ in "3.12.2" },
            signingIdentity: "-"
        )
        #expect(report.isReady)
        #expect(report.warningChecks.contains { $0.id == "python_isolation" })
        let signingWarning = report.warningChecks.first { $0.id == "signing_identity" }
        #expect(signingWarning != nil)
        #expect(signingWarning?.message.contains("TCC") == true)
    }

    @Test func startRefusesInvalidPlanWithoutLaunchingOrStoringToken() async throws {
        let fixture = try makeTempRepo(includeVenvPython: false)
        defer { try? FileManager.default.removeItem(at: fixture.root) }

        let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: fixture.root)
        let manager = BrainProcessManager()
        let secrets = InMemorySecretStore()

        do {
            try await manager.start(plan: plan, secrets: secrets)
            Issue.record("Expected start() to fail readiness validation for /usr/bin/env fallback")
        } catch let error as BrainProcessError {
            if case .readinessFailed(let report) = error {
                #expect(!report.isReady)
                #expect(report.blockingChecks.contains { $0.id == "python_executable" })
            } else {
                Issue.record("Unexpected BrainProcessError: \(error)")
            }
        }
        #expect(await manager.isRunning == false)
        #expect(await manager.ownerToken == nil)
        #expect(await manager.activePlan == nil)
    }
}
