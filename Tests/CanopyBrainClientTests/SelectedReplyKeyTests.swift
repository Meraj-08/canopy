import Foundation
import Testing
@testable import CanopyBrainClient

private final class SyntheticAccounts: SecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var accounts = [String]()
    var reads: [String] { lock.withLock { accounts } }
    var revokeDuringRead: (@Sendable () -> Void)?
    var missing = false
    func getSecret(for account: String) throws -> String? {
        lock.withLock { accounts.append(account) }
        revokeDuringRead?()
        return missing ? nil : "fixture-value"
    }
    func setSecret(_ value: String, for account: String) throws { Issue.record("Unexpected write") }
    func deleteSecret(for account: String) throws { Issue.record("Unexpected deletion") }
    func configuredAccounts(_ accounts: [String]) -> [String] { Issue.record("Unexpected enumeration"); return [] }
}

struct SelectedReplyKeyTests {
    private func fixture() throws -> URL {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let python = root.appending(path: ".venv/bin/python3")
        try FileManager.default.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        #!/bin/sh
        [ "$*" = "-m canopy_brain.connection_reply" ] || exit 1
        /bin/cat > input
        [ -z "$CANOPY_OWNER_TOKEN$OPENROUTER_API_KEY$CANOPY_DEXTER_KEY" ] || exit 2
        case "$(/bin/cat input)" in
          *openai:*) expected="fixture-value::" ;;
          *anthropic:*) expected=":fixture-value:" ;;
          *gemini:*) expected="::fixture-value" ;;
          *) expected="::" ;;
        esac
        [ "$OPENAI_API_KEY:$ANTHROPIC_API_KEY:$GEMINI_API_KEY" = "$expected" ] || exit 3
        /usr/bin/sed 's/^{/{"schema_version":1,"code":"answered",/' input
        """#.utf8).write(to: python)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: python.path)
        return root
    }

    private func consent(_ model: PlannerModelSelection, _ recipient: String, billing: Bool = true) -> ModelReplyConsent {
        ModelReplyConsent(model: model, recipient: recipient, useApproved: true, sharingApproved: true,
                          billingApproved: billing, maxSpendUSD: 1)
    }

    @Test(arguments: ["openai", "anthropic", "gemini"])
    func onlySelectedAccount(_ provider: String) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = UUID(), store = SyntheticAccounts()
        let model = PlannerModelSelection(routeID: provider, modelID: "fixture")
        let account = try #require(ModelReplyAccount(provider: provider))
        let grant = consent(model, account.recipient)
        let key = try #require(SelectedReplyKey(repoRoot: root, model: model, sessionID: session,
            localOnly: false, consent: grant, remainingUSD: 1, secrets: store))
        let proof = try await key.check()
        #expect(proof.model == model && proof.sessionID == session)
        let input = try String(contentsOf: root.appending(path: "input"), encoding: .utf8)
        #expect(!input.contains("fixture-value"))
        await #expect(throws: ModelReplyCheckError.rejected("auth_required")) {
            _ = try await key.check()
        }
        #expect(store.reads == [account.rawValue])
    }

    @Test func deniedOrRevokedNeverLaunches() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = UUID()
        let model = PlannerModelSelection(routeID: "openai", modelID: "fixture")
        let grant = consent(model, "OpenAI")
        for mode in ["revoked", "during", "missing"] {
            let store = SyntheticAccounts()
            for invalid in [nil, consent(PlannerModelSelection(routeID: "openai", modelID: "other"), "OpenAI"), consent(model, "Google"), consent(model, "OpenAI", billing: false)] {
                #expect(SelectedReplyKey(repoRoot: root, model: model, sessionID: session,
                    localOnly: false, consent: invalid, remainingUSD: 1, secrets: store) == nil)
            }
            for cap in [0, 0.2, Double.infinity, Double.nan] {
                #expect(SelectedReplyKey(repoRoot: root, model: model, sessionID: session,
                    localOnly: false, consent: grant, remainingUSD: cap, secrets: store) == nil)
            }
            #expect(SelectedReplyKey(repoRoot: root, model: model, sessionID: session,
                localOnly: true, consent: grant, remainingUSD: 1, secrets: store) == nil)
            let key = try #require(SelectedReplyKey(repoRoot: root, model: model, sessionID: session,
                localOnly: false, consent: grant, remainingUSD: 1, secrets: store))
            if mode == "revoked" { key.revoke() }
            if mode == "during" { store.revokeDuringRead = { [weak key] in key?.revoke() } }
            store.missing = mode == "missing"
            await #expect(throws: (any Error).self) { _ = try await key.check() }
            #expect(store.reads == (["during", "missing"].contains(mode) ? ["OPENAI_API_KEY"] : []))
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "input").path))
        }
    }
}
