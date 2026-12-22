import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct CredentialLifecycleTests {
    @Test func settingsRetireChildAndHintConsentBeforeReconnect() async throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = URL.temporaryDirectory.appending(path: name)
        let fm = FileManager.default
        let manager = BrainProcessManager()
        defer {
            _ = manager.stopForQuit()
            defaults.removePersistentDomain(forName: name)
            try? fm.removeItem(at: root)
        }
        defaults.set(false, forKey: "canopy.localOnly")
        defaults.set(1.0, forKey: "canopy.maxSpendUSD")
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, processManager: manager,
                                            conversations: ConversationStore(inMemory: true))
        let store = try #require(session.keychain as? InMemorySecretStore)
        let python = root.appending(path: ".venv/bin/python3")
        let package = root.appending(path: "brain/src/canopy_brain")
        try fm.createDirectory(at: package, withIntermediateDirectories: true)
        try fm.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in ["__init__.py", "cli.py"] { try Data().write(to: package.appending(path: file)) }
        try Data("[project]\n".utf8).write(to: root.appending(path: "brain/pyproject.toml"))
        let script = #"""
        #!/bin/sh
        if [ "$1" = -c ]; then echo probe >> "$0.probes"; echo 3.12.0; exit; fi
        case "$GEMINI_API_KEY:$ANTHROPIC_API_KEY" in
          first:) echo original ;;
          second:) echo replaced ;;
          :other) echo anthropic ;;
          :) echo absent ;;
          *) echo unexpected ;;
        esac >> starts
        read -r line
        """#
        try Data(script.utf8).write(to: python)
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
        func plan(_ chain: String) throws -> BrainLaunchPlan {
            let p = try BrainProcessManager.makeLaunchPlan(repoRoot: root, providerChain: chain)
            return BrainLaunchPlan(executablePath: p.executablePath, arguments: p.arguments,
                workingDirectory: p.workingDirectory, host: p.host, port: p.port, providerChain: p.providerChain,
                maxSpendUSD: p.maxSpendUSD, localOnly: false, logFilePath: root.appending(path: "log").path)
        }
        let gemini = try plan("gemini:fixture")
        let starts = root.appending(path: "starts")
        func start(_ plan: BrainLaunchPlan, expected: [String]) async throws {
            try await session.prepareManagedConnection(plan, autoStart: true)
            for _ in 0..<100 {
                let lines = (try? String(contentsOf: starts, encoding: .utf8)) ?? ""
                if lines.split(separator: "\n").count >= expected.count { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            let lines = try String(contentsOf: starts, encoding: .utf8)
            #expect(lines.split(separator: "\n").map(String.init) == expected)
        }
        func retire() async {
            session.plannerPrivacyChanged()
            await session.credentialShutdown?.value
            #expect(await !manager.isRunning)
            #expect(await !manager.hasGeminiCredential)
            #expect(await manager.ownerToken == nil)
            #expect(session.activeTextChoice == nil)
        }
        let hints = session.writtenHints
        func expectUnavailable() async throws {
            hints.presented = true
            hints.question = "Where is Export?"
            hints.send(toGoogleWithConsent: session)
            for _ in 0..<100 where hints.request != nil { try await Task.sleep(for: .milliseconds(10)) }
            #expect(hints.result?.contains("Hint unavailable") == true)
            hints.cancel()
        }
        try store.setSecret("first", for: "GEMINI_API_KEY")
        try store.setSecret("other", for: "ANTHROPIC_API_KEY")
        try await start(gemini, expected: ["original"])
        #expect(await manager.hasGeminiCredential)
        hints.presented = true
        hints.question = "Where is Export?"
        await Task.yield()
        #expect(hints.request == nil && hints.result == nil)
        let model = PlannerModelSelection(routeID: "gemini", modelID: "fixture")
        session.persistPlannerModel(model)
        let choice = try #require(ModelTextChoice(model: model, company: "Google", sendNamesAndText: true))
        #expect(session.saveTextChoice(choice, revision: session.sharingRevision))
        let original = await manager.ownerToken
        try #require(original != nil)
        let probes = python.appendingPathExtension("probes")
        let before = try Data(contentsOf: probes)
        let reads = store.readCount
        for chain in ["gemini:fixture,codex-app-server:chat", "codex-app-server:chat,gemini:fixture",
                      "gemini:fixture,codex-acp:chat", "codex-acp:chat,gemini:fixture"] {
            let invalid = try plan(chain)
            for auto in [true, false] {
                do {
                    try await session.prepareManagedConnection(invalid, autoStart: auto)
                    Issue.record("Mixed request reused or replaced the child")
                } catch BrainProcessError.mixedSubscriptionRoutes {}
                #expect(store.readCount == reads)
                #expect(try Data(contentsOf: probes) == before)
                #expect(try String(contentsOf: starts, encoding: .utf8) == "original\n")
                #expect(await manager.ownerToken == original)
                #expect(await manager.requestedPlan == gemini)
                #expect(await manager.isRunning)
                #expect(session.activeTextChoice == choice)
            }
        }
        try await start(gemini, expected: ["original"])
        #expect(await manager.ownerToken == original)
        #expect(session.activeTextChoice == choice)
        try store.setSecret("second", for: "GEMINI_API_KEY")
        try await start(gemini, expected: ["original", "replaced"])
        #expect(await manager.ownerToken != original)
        #expect(session.activeTextChoice == nil)
        try store.deleteSecret(for: "GEMINI_API_KEY")
        try await start(gemini, expected: ["original", "replaced", "absent"])
        #expect(await !manager.hasGeminiCredential)
        try await expectUnavailable()
        await retire()
        try store.setSecret("first", for: "GEMINI_API_KEY")
        try await start(gemini, expected: ["original", "replaced", "absent", "original"])
        hints.presented = true
        hints.question = "Where is Export?"
        #expect(session.saveTextChoice(choice, revision: session.sharingRevision))
        let revision = session.sharingRevision
        try #require(session.activeTextChoice == choice)
        try #require(await manager.isRunning)
        let pending = Task<Void, Error> { try await Task.sleep(for: .seconds(10)) }
        defer { pending.cancel() }
        session.connectionAttempt = pending
        hints.send(toGoogleWithConsent: session)
        #expect(hints.request != nil)
        await retire()
        #expect(pending.isCancelled && session.connectionAttempt == nil)
        #expect(session.requiresFreshSetupPlan)
        #expect(session.sharingRevision != revision)
        #expect(!session.saveTextChoice(choice, revision: revision))
        #expect(session.activeTextChoice == nil)
        #expect(!hints.presented && hints.request == nil)
        try await start(plan("anthropic:fixture"), expected: ["original", "replaced", "absent", "original", "anthropic"])
        try await expectUnavailable()
        try store.deleteSecret(for: "ANTHROPIC_API_KEY")
        do {
            try await session.prepareManagedConnection(plan("anthropic:fixture"), autoStart: false)
            Issue.record("Reused a revoked credential")
        } catch is BrainProtocolError {}
        #expect(await !manager.isRunning)
        defaults.set(true, forKey: "canopy.localOnly")
        hints.presented = true
        hints.question = "Where is Export?"
        hints.send(toGoogleWithConsent: session)
        #expect(hints.request == nil && hints.result == nil)
        await retire()
    }
}
