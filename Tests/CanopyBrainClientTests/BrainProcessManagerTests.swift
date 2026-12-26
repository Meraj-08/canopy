import Foundation
import Testing
@testable import CanopyBrainClient

struct BrainProcessManagerTests {
    private static let keys = BrainProcessManager.knownKeyEnvVars

    /// Starts a stand-in helper that writes down the environment it really received.
    private func launch(chain: String) async throws -> [String: String] {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canopy-env-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let package = root.appendingPathComponent("brain/src/canopy_brain")
        let python = root.appendingPathComponent(".venv/bin/python3")
        for folder in [package, python.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for name in ["__init__.py", "cli.py"] { try Data().write(to: package.appendingPathComponent(name)) }
        try Data("[project]\n".utf8).write(to: root.appendingPathComponent("brain/pyproject.toml"))
        try Data("""
        #!/bin/sh
        if [ "$1" = "-c" ]; then echo 3.11.13; exit; fi
        /usr/bin/env > env.part && /bin/mv env.part env.txt
        """.utf8).write(to: python)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)

        let made = try BrainProcessManager.makeLaunchPlan(repoRoot: root, providerChain: chain, localOnly: false,
                                                          subscriptionAllowCloud: true)
        let plan = BrainLaunchPlan(executablePath: made.executablePath, arguments: made.arguments,
                                   workingDirectory: made.workingDirectory, host: made.host, port: made.port,
                                   providerChain: made.providerChain, maxSpendUSD: made.maxSpendUSD, localOnly: made.localOnly,
                                   logFilePath: root.appendingPathComponent("brain.log").path)
        let secrets = InMemorySecretStore()
        for key in Self.keys { try secrets.setSecret("saved-" + key, for: key) }
        let manager = BrainProcessManager()
        try await manager.start(plan: plan, secrets: secrets)
        let file = root.appendingPathComponent("env.txt")
        for _ in 0..<500 where !FileManager.default.fileExists(atPath: file.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        await manager.stop()
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        return Dictionary(lines.compactMap { line in
            line.firstIndex(of: "=").map { (String(line[..<$0]), String(line[line.index(after: $0)...])) }
        }, uniquingKeysWith: { first, _ in first })
    }

    @Test(arguments: ["codex-app-server:m", "codex-acp:m", "antigravity-acp:m", "grok-acp:m,ollama:local", "GROK-ACP:m"])
    func aPlanNeverStartsWithSavedKeys(chain: String) async throws {
        let environment = try await launch(chain: chain)
        for key in Self.keys { #expect(environment[key] == nil, "\(key) reached a plan") }
        #expect(!environment.values.contains { $0.contains("saved-") })
        #expect(environment["CANOPY_OWNER_TOKEN"]?.isEmpty == false)
        #expect(environment["PYTHONPATH"]?.hasSuffix("brain/src") == true)
        #expect(environment["HOME"] == ProcessInfo.processInfo.environment["HOME"])
        let shell: Set = ["PWD", "SHLVL", "_", "OLDPWD", "__CF_USER_TEXT_ENCODING"]
        let allowed = shell.union(PlannerProviderUtility.inheritedNames)
            .union(["CANOPY_OWNER_TOKEN", BrainChild.lifelineVariable, "PYTHONPATH", "PYTHONNOUSERSITE", "PYTHONDONTWRITEBYTECODE",
                    "CANOPY_STT", "CANOPY_WHISPER_BIN", "CANOPY_WHISPER_MODEL", "CANOPY_WHISPER_SERVER_URL"])
        #expect(Set(environment.keys).subtracting(allowed).isEmpty)
        #expect(environment[BrainChild.lifelineVariable] == "1", "Only a fixed marker, never a value from this Mac")
    }

    @Test func aPaidKeyRouteStillGetsItsKeys() async throws {
        let environment = try await launch(chain: "openai:m")
        for key in Self.keys { #expect(environment[key] == "saved-" + key) }
    }

    @Test func plansInheritOnlyListedNames() {
        let source = ["HOME": "/Users/me", "PATH": "relative:/usr/bin", "OPENAI_API_KEY": "k", "ANTHROPIC_BASE_URL": "u",
                      "AWS_SECRET_ACCESS_KEY": "s", "HTTPS_PROXY": "p", "CODEX_HOME": "c", "CANOPY_MCP_TOKEN": "t",
                      "DYLD_INSERT_LIBRARIES": "d", "CANOPY_WHISPER_MODEL": "/m"]
        #expect(BrainProcessManager.inheritedEnvironment(usesPlan: true, from: source)
            == ["HOME": "/Users/me", "PATH": "/usr/bin", "CANOPY_WHISPER_MODEL": "/m"])
        #expect(BrainProcessManager.inheritedEnvironment(usesPlan: false, from: source) == source)
        #expect(!ModelAccountCheck.usesPlan("openai:codex-acp") && !ModelAccountCheck.usesPlan(""))
        #expect(ModelAccountCheck.usesPlan("ollama:a, codex-acp:b"))
    }
}
