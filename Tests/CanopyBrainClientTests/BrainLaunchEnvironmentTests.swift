import Foundation
import Testing
@testable import CanopyBrainClient

struct BrainLaunchEnvironmentTests {
    private final class Store: SecretStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var reads: [String] = []
        private let values = InMemorySecretStore()
        var lookups: [String] { lock.withLock { reads } }
        func getSecret(for account: String) throws -> String? {
            lock.withLock { reads.append(account) }
            return try values.getSecret(for: account)
        }
        func setSecret(_ value: String, for account: String) throws { try values.setSecret(value, for: account) }
        func deleteSecret(for account: String) throws { try values.deleteSecret(for: account) }
        func configuredAccounts(_ accounts: [String]) -> [String] {
            Issue.record("Unexpected account enumeration")
            return []
        }
    }

    @Test func onlyExplicitPlannerAccounts() throws {
        let cases: [(String, Bool, [String])] = [
            ("", false, []), ("openai:chat", true, []), ("ollama:chat:7b", false, []),
            ("codex-app-server:chat,antigravity-acp:test,grok-acp:test", false, []),
            ("codex-app-server:chat,openai:chat", false, []),
            ("openai:chat,codex-app-server:chat", false, []),
            ("gemini:chat,antigravity-acp:test", false, []),
            ("grok-acp:test,anthropic:chat", false, []),
            ("fake:test,openai:chat", false, []), ("openai:,gemini:test", false, []),
            ("other:openai:chat,openai:chat", false, []),
            ("openai-realtime:chat,gemini-live:test,dexter:test", false, []),
            ("openai:chat,openai:other,anthropic:chat", false, ["OPENAI_API_KEY", "ANTHROPIC_API_KEY"]),
            ("gemini:test", false, ["GEMINI_API_KEY"]), ("openrouter:test", false, ["OPENROUTER_API_KEY"])
        ]
        for (chain, local, expected) in cases {
            let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: .temporaryDirectory,
                providerChain: chain, localOnly: local)
            let store = Store()
            for key in BrainProcessManager.knownKeyEnvVars { try store.setSecret("synthetic", for: key) }
            let env = try BrainProcessManager.launchEnvironment(plan: plan, token: "fixture",
                                                                secrets: store, verifiedExternalModelPath: nil)
            #expect(store.lookups == expected)
            #expect(Set(env.keys).intersection(BrainProcessManager.knownKeyEnvVars) == Set(expected))
            #expect(env["CANOPY_STT"] == nil && env["CANOPY_MCP_TOKEN"] == nil)
            #expect(env["PYTHONPATH"] == plan.brainSourcePath)
            #expect(!plan.arguments.contains("synthetic"))
        }
    }

    @Test func probeAndRestartsUseFreshEnvironments() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let python = root.appendingPathComponent(".venv/bin/python3")
        let package = root.appendingPathComponent("brain/src/canopy_brain")
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        try fm.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in ["__init__.py", "cli.py"] { try Data().write(to: package.appendingPathComponent(file)) }
        try Data("[project]\n".utf8).write(to: root.appendingPathComponent("brain/pyproject.toml"))
        let capture = root.appendingPathComponent("names")
        let script = """
        #!/bin/sh
        case "$1" in -c) mode=probe ;; *) mode=serve ;; esac
        flags=""
        [ -z "$CANOPY_OWNER_TOKEN" ] || flags="$flags owner"
        [ -z "$PYTHONPATH" ] || flags="$flags source"
        [ -z "$OPENAI_API_KEY" ] || flags="$flags openai"
        [ -z "$GEMINI_API_KEY" ] || flags="$flags gemini"
        [ -z "$ANTHROPIC_API_KEY$OPENROUTER_API_KEY$CANOPY_DEXTER_KEY$CANOPY_STT$CANOPY_MCP_TOKEN$PARENT_SECRET" ] || flags="$flags leaked"
        echo "$mode$flags" >> '\(capture.path)'
        if [ "$mode" = probe ]; then echo 3.12.0; fi
        """
        try Data(script.utf8).write(to: python)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: python.path)
        let store = Store()
        for key in BrainProcessManager.knownKeyEnvVars { try store.setSecret("fixture", for: key) }
        #expect(BrainProcessManager.probePythonVersion(at: python.path) == "3.12.0")
        #expect(store.lookups.isEmpty)
        let manager = BrainProcessManager()
        defer { _ = manager.stopForQuit() }
        let chains = ["openai:chat", "openai:chat", "gemini:test", "",
                      "codex-app-server:chat,antigravity-acp:chat", "ollama:chat"]
        for (index, chain) in chains.enumerated() {
            if index == 4 { try store.setSecret("fixture", for: "OPENAI_API_KEY") }
            if index == 1 { try store.deleteSecret(for: "OPENAI_API_KEY") }
            let p = try BrainProcessManager.makeLaunchPlan(repoRoot: root, providerChain: chain)
            let plan = BrainLaunchPlan(executablePath: p.executablePath, arguments: p.arguments,
                workingDirectory: p.workingDirectory, host: p.host, port: p.port, providerChain: p.providerChain,
                maxSpendUSD: p.maxSpendUSD, localOnly: false, logFilePath: root.appendingPathComponent("log").path)
            let previous = store.lookups
            try await manager.start(plan: plan, secrets: store)
            if index >= 3 { #expect(store.lookups == previous) }
            for _ in 0..<100 {
                if try String(contentsOf: capture, encoding: .utf8).split(separator: "\n").count >= 3 + 2 * index { break }
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        await manager.stop()
        let before = try Data(contentsOf: capture)
        let previous = store.lookups
        for vendor in ["codex-app-server", "codex-acp", "antigravity-acp", "grok-acp", "claude-code"] {
            for chain in ["\(vendor):chat,openai:chat", "openai:chat,\(vendor):chat", "ollama:chat,\(vendor):chat"] {
                let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: root, providerChain: chain)
                await #expect(throws: BrainProcessError.mixedSubscriptionRoutes) {
                    try await manager.start(plan: plan, secrets: store)
                }
                #expect(store.lookups == previous)
                #expect(try Data(contentsOf: capture) == before)
                #expect(await manager.activePlan == nil)
            }
        }
        let lines = try String(contentsOf: capture, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(lines == ["probe", "probe", "serve owner source openai", "probe", "serve owner source",
                          "probe", "serve owner source gemini", "probe", "serve owner source",
                          "probe", "serve owner source", "probe", "serve owner source"])
        #expect(store.lookups == ["OPENAI_API_KEY", "OPENAI_API_KEY", "GEMINI_API_KEY"])
    }
}
