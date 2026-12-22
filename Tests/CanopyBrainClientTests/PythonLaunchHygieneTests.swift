import Foundation
import Testing
@testable import CanopyBrainClient

/// Bundled Python must never write into Canopy.app: one new file breaks its signature.
@Suite(.serialized) struct PythonLaunchHygieneTests {
    /// A sealed-bundle layout whose Python stand-in caches bytecode exactly when the real one would.
    private func makeFakeBundle() throws -> (temp: URL, resources: URL, python: URL, log: URL) {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("canopy-hygiene-\(UUID().uuidString)")
        let resources = temp.appendingPathComponent("Fake.app/Contents/Resources")
        let python = resources.appendingPathComponent("python/bin/python3")
        let package = resources.appendingPathComponent("brain/src/canopy_brain")
        try fm.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        for name in ["__init__.py", "cli.py"] { try Data("#\n".utf8).write(to: package.appendingPathComponent(name)) }
        try Data("[project]\n".utf8).write(to: resources.appendingPathComponent("brain/pyproject.toml"))
        let log = temp.appendingPathComponent("launches.log")
        let script = """
        #!/bin/sh
        if [ -z "$PYTHONDONTWRITEBYTECODE" ]; then mkdir -p '\(resources.path)/python/lib/__pycache__'; fi
        printf '%s|%s|%s\\n' "$PYTHONDONTWRITEBYTECODE" "$PYTHONNOUSERSITE" "$*" >> '\(log.path)'
        case "$*" in -c*) echo 3.12.0 ;; esac
        """
        try Data(script.utf8).write(to: python)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        return (temp, resources, python, log)
    }

    private func files(in root: URL) -> Set<String> {
        Set(FileManager.default.enumerator(atPath: root.path)?.compactMap { $0 as? String } ?? [])
    }

    private func launches(_ log: URL, expecting count: Int) async throws -> [String] {
        for _ in 0..<100 {
            let lines = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
            if lines.count >= count { return lines }
            try await Task.sleep(for: .milliseconds(50))
        }
        return (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").map(String.init) ?? []
    }

    @Test func everyPythonLaunchLeavesTheBundleUntouched() async throws {
        let fake = try makeFakeBundle()
        defer { try? FileManager.default.removeItem(at: fake.temp) }
        let app = fake.temp.appendingPathComponent("Fake.app")
        let before = files(in: app)

        // The stand-in prints no JSON, so the one-shot utilities report a decoding error after launching.
        #expect(BrainProcessManager.probePythonVersion(at: fake.python.path) == "3.12.0")
        _ = try? await PlannerProviderUtility.run(.status, routeID: "codex-acp", repoRoot: fake.resources)
        _ = try? await ClaudeExternalAgentUtility.status(repoRoot: fake.resources, optInEnabled: false)
        _ = try? await ClaudeExternalAgentUtility.login(repoRoot: fake.resources, optInEnabled: true)
        let session = ClaudeExternalAgentSession()
        for await _ in try await session.start(repoRoot: fake.resources, cwd: fake.temp, optInEnabled: true) {}
        let manager = BrainProcessManager()
        try await manager.start(plan: plan(resources: fake.resources, port: 8765, log: fake.temp),
                                secrets: InMemorySecretStore())

        // start() repeats the version check before it launches the brain.
        let lines = try await launches(fake.log, expecting: 7)
        await manager.stop()
        for marker in ["-c ", "subscription status", "external-agent status", "external-agent login",
                       "external-agent run", "canopy_brain.cli serve"] {
            #expect(lines.contains { $0.contains(marker) }, "missing launch: \(marker)")
        }
        #expect(lines.count == 7)
        #expect(lines.allSatisfy { $0.hasPrefix("1|1|") }, "\(lines)")
        #expect(files(in: app) == before)
    }

    @Test func callerEnvironmentCannotReenableBytecodeCaches() {
        let bundled = "/Applications/Canopy.app/Contents/Resources/python/bin/python3"
        let env = BrainProcessManager.pythonEnvironment(["PYTHONDONTWRITEBYTECODE": "", "HOME": "/h"], executablePath: bundled)
        #expect(env == ["PYTHONDONTWRITEBYTECODE": "1", "PYTHONNOUSERSITE": "1", "HOME": "/h"])
        #expect(BrainProcessManager.pythonEnvironment([:], executablePath: "/repo/.venv/bin/python3")
            == ["PYTHONDONTWRITEBYTECODE": "1"])
    }

    /// Set CANOPY_TEST_SIGNED_APP to a disposable signed copy, never the installed app.
    @Test(.enabled(if: signedApp != nil, "Set CANOPY_TEST_SIGNED_APP to a disposable signed Canopy.app"))
    func signatureSurvivesRepeatedBrainStarts() async throws {
        let app = URL(fileURLWithPath: try #require(Self.signedApp))
        let logs = FileManager.default.temporaryDirectory.appendingPathComponent("canopy-seal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logs) }
        let before = files(in: app)
        #expect(try verifySignature(app) == 0)
        for run in 0..<4 {
            let manager = BrainProcessManager()
            let plan = try plan(resources: app.appendingPathComponent("Contents/Resources"), port: 18_770 + run, log: logs)
            #expect(plan.executablePath.hasPrefix(app.path))
            try await manager.start(plan: plan, secrets: InMemorySecretStore())
            #expect(await listening(on: plan.port), "brain \(run) did not start")
            await manager.stop()
            #expect(try verifySignature(app) == 0, "signature broken after start \(run)")
        }
        #expect(files(in: app) == before)
    }

    private static let signedApp = ProcessInfo.processInfo.environment["CANOPY_TEST_SIGNED_APP"]

    private func plan(resources: URL, port: Int, log: URL) throws -> BrainLaunchPlan {
        let base = try BrainProcessManager.makeLaunchPlan(repoRoot: resources, port: port, localOnly: true)
        return BrainLaunchPlan(
            executablePath: base.executablePath, arguments: base.arguments, workingDirectory: base.workingDirectory,
            host: base.host, port: base.port, providerChain: base.providerChain, maxSpendUSD: base.maxSpendUSD,
            localOnly: base.localOnly, logFilePath: log.appendingPathComponent("brain.log").path
        )
    }

    private func verifySignature(_ app: URL) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "--deep", "--strict", app.path]
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private func listening(on port: Int) async -> Bool {
        for _ in 0..<100 {
            let descriptor = socket(AF_INET, SOCK_STREAM, 0)
            defer { close(descriptor) }
            var address = sockaddr_in()
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = in_port_t(port).bigEndian
            address.sin_addr.s_addr = inet_addr("127.0.0.1")
            let status = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if status == 0 { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }
}
