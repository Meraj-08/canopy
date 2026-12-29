import Foundation
import Testing
@testable import CanopyBrainClient

struct HostedModelTests {
    @Test(arguments: ["deepseek:deepseek-flash", "compatible:chat"])
    func hostedLaunchPreservesSpendingLimit(_ provider: String) throws {
        for cap in [0.0, -1, .nan, .infinity, -.infinity] {
            #expect(throws: HostedModelError.invalidSpendingLimit) {
                _ = try BrainProcessManager.makeLaunchPlan(repoRoot: .temporaryDirectory,
                    providerChain: provider, maxSpendUSD: cap, pythonExecutable: "/usr/bin/true")
            }
        }
        let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: .temporaryDirectory,
            providerChain: provider, maxSpendUSD: 0.0000007, pythonExecutable: "/usr/bin/true")
        let index = try #require(plan.arguments.firstIndex(of: "--max-cost"))
        #expect(Double(plan.arguments[index + 1]) == plan.maxSpendUSD)
    }

    @Test func rejectAmbiguousOrInsecureAddresses() {
        for address in ["http://localhost:8080/v1", "http://example.org", "http://127.0.0.2", "https://user@example.org",
                        "https://example.org?key=bad", "https://example.org/#fragment", "https://example.org/../v1",
                        "https://example.org:65536", "https://example.org/%2F", "https://example.org\\@bad.org",
                        "https://169.254.169.254", "http://localhost.example.org", "https://.example.org"] {
            #expect(CompatibleServer(baseURL: address, model: "chat") == nil)
        }
        for address in ["https://localhost:8080/v1", "http://127.0.0.1:8080/v1", "http://[::1]:8080/v1"] {
            #expect(CompatibleServer(baseURL: address, model: "chat")?.recipient == address + "/chat/completions")
        }
    }

    @Test func accountAndConsentBoundToDestination() throws {
        let a = try #require(CompatibleServer(baseURL: "https://one.example/v1/", model: "chat",
                                               inputPerMillion: 1, outputPerMillion: 2))
        let b = try #require(CompatibleServer(baseURL: "https://two.example/v1", model: "chat",
                                               inputPerMillion: 1, outputPerMillion: 2))
        let unknown = try #require(CompatibleServer(baseURL: a.baseURL, model: "chat"))
        #expect(a.recipient == "https://one.example/v1/chat/completions")
        #expect(a.keychainAccount != b.keychainAccount)
        #expect(unknown.priceDescription.contains("unknown"))
        let store = InMemorySecretStore()
        try store.setSecret("fixture", for: a.keychainAccount)
        let plan = try BrainProcessManager.makeLaunchPlan(repoRoot: .temporaryDirectory,
            providerChain: a.selection.providerSpec, localOnly: false, pythonExecutable: "/usr/bin/true")
        var env = ["DEEPSEEK_API_KEY": "ignored", "CANOPY_COMPATIBLE_API_KEY": "ignored"]
        func prepare(_ approved: HostedModel?) throws {
            try BrainProcessManager.configureHostedAccount(in: &env, plan: plan, approved: approved, secrets: store)
        }
        #expect(throws: HostedModelError.consentRequired) { try prepare(nil) }
        #expect(throws: HostedModelError.priceUnknown) { try prepare(.compatible(unknown)) }
        #expect(throws: HostedModelError.keyRequired) { try prepare(.compatible(b)) }
        #expect(env["CANOPY_COMPATIBLE_API_KEY"] == nil)
        try prepare(.compatible(a))
        #expect(env["CANOPY_COMPATIBLE_API_KEY"] == "fixture")
        #expect(env["DEEPSEEK_API_KEY"] == nil)
        #expect(env["CANOPY_COMPATIBLE_SERVER"]?.contains("fixture") == false)
    }

    @Test func noKeyLookupBeforeExactConsentAndPrice() async throws {
        let server = try #require(CompatibleServer(baseURL: "https://one.example/v1", model: "chat"))
        let check = ModelReplyCheckService(repoRoot: .temporaryDirectory) { _, _ in Issue.record("Key read") }
        for recipient in ["OpenAI", server.recipient] {
            let grant = ModelReplyConsent(model: server.selection, recipient: recipient, useApproved: true,
                sharingApproved: true, billingApproved: true, maxSpendUSD: 1, compatible: server)
            let expected = recipient == server.recipient ? "price_unknown" : "consent_required"
            await #expect(throws: ModelReplyCheckError.rejected(expected)) {
                _ = try await check.check(server.selection, sessionID: UUID(), localOnly: false, consent: grant)
            }
        }
    }
}

extension HostedModelTests {
    @Test func replyAndReportedCostStayWithApprovedServer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appending(path: ".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(#"""
        #!/bin/sh
        /bin/cat > input
        [ -z "$OPENAI_API_KEY$GEMINI_API_KEY$ANTHROPIC_API_KEY" ] || exit 1
        case "$(/bin/cat input)" in
          *compatible:chat*)
            [ "$CANOPY_COMPATIBLE_API_KEY:$DEEPSEEK_API_KEY" = "server-fixture:" ] || exit 2
            /usr/bin/sed 's|^{|{"recipient":"https://one.example/v1/chat/completions",|' input > result ;;
          *deepseek:*)
            [ "$CANOPY_COMPATIBLE_API_KEY:$DEEPSEEK_API_KEY" = ":company-fixture" ] || exit 3
            /bin/cp input result ;;
          *) exit 4 ;;
        esac
        /usr/bin/sed 's/^{/{"schema_version":1,"code":"answered","reserved_usd":0.002,"usage_usd":0.001,/' result
        """#.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let server = try #require(CompatibleServer(baseURL: "https://one.example/v1", model: "chat",
                                                   inputPerMillion: 1, outputPerMillion: 2))
        let store = InMemorySecretStore()
        let session = UUID()
        try store.setSecret("server-fixture", for: server.keychainAccount)
        try store.setSecret("company-fixture", for: HostedModel.deepSeekFlash.keychainAccount)
        for route in [HostedModel.deepSeekFlash, .deepSeekPro, .compatible(server)] {
            let custom = route.selection == server.selection ? server : nil
            #expect(route.disclosure.contains(route.recipient))
            let approval = ModelReplyConsent(model: route.selection, recipient: route.recipient, useApproved: true,
                sharingApproved: true, billingApproved: true, maxSpendUSD: 1, compatible: custom)
            let grant = try #require(SelectedReplyKey(repoRoot: root, model: route.selection, sessionID: session,
                localOnly: false, consent: approval, remainingUSD: 1, secrets: store))
            let proof = try await grant.check()
            #expect(proof.usageDifferenceUSD == -0.001)
            #expect(proof.reservedUSD == 0.002)
            let input = try String(contentsOf: root.appending(path: "input"), encoding: .utf8)
            #expect(!input.contains("fixture"))
            guard let custom else { continue }
            let changed = try #require(CompatibleServer(baseURL: "https://two.example/v1", model: "chat",
                                                        inputPerMillion: 1, outputPerMillion: 2))
            for current in [custom, changed] {
                let req = ConnectionRequest(check_online: nil, managed_billing: false,
                    stored_keys: ["compatible-api": true], verified_local: [:],
                    saved_api_model: current.selection.providerSpec, compatible: current)
                let wire = #"{"schema_version":1,"state":"no_model","connections":[{"route_id":"compatible-api","name":"Server","recipient":"\#(current.recipient)","local":false,"key_stored":true,"usable":false,"code":"key_unverified","detail":"Key saved","models":["chat"]}]}"#
                let report = try ModelConnectionReport(data: Data(wire.utf8), request: req, answered: proof,
                    sessionID: session, keyRevision: proof.keyRevision)
                #expect(report.working == (current == custom ? current.selection : nil))
            }
        }
    }
}
