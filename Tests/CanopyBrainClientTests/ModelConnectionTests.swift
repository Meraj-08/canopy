import Foundation
import LocalAuthentication
import Security
import Testing
@testable import CanopyBrainClient

struct ModelConnectionTests {
    private let session = UUID()
    @Test func keychainPresenceRequestsNeitherDataNorInteraction() {
        let store = KeychainStore(service: "fixture")
        for (status, expected) in [(errSecSuccess, true as Bool?), (errSecItemNotFound, false),
                                   (errSecInteractionNotAllowed, nil), (errSecAuthFailed, nil)] {
            let answer = store.presence(for: "account") { query in
                #expect(query[kSecAttrService as String] as? String == "fixture")
                #expect(query[kSecAttrAccount as String] as? String == "account")
                #expect(query[kSecReturnData as String] == nil)
                #expect(query[kSecValueData as String] == nil)
                let context = query[kSecUseAuthenticationContext as String] as? LAContext
                #expect(context?.interactionNotAllowed == true)
                return status
            }
            #expect(answer == expected)
        }
    }

    private let saved = #"{"route_id":"openai-api","name":"OpenAI API","recipient":"OpenAI","local":false,"key_stored":true,"usable":false,"code":"key_unverified","detail":"Key saved","models":[]}"#
    private let plan = #"{"route_id":"codex-app-server","name":"Codex","recipient":"OpenAI","local":false,"installed":true,"signed_in":true,"usable":false,"code":"billing_unverified","detail":"Check billing","models":["chat"]}"#
    private let local = #"{"route_id":"ollama-local","name":"Ollama","recipient":"This Mac","local":true,"installed":true,"usable":true,"code":"ready","detail":"Listed","models":["chat:7b"],"provider_spec":"ollama:chat:7b"}"#

    private func decode(_ rows: [String], ready: Bool = false, answered: String? = nil) throws -> ModelConnectionReport {
        let request = ConnectionRequest(check_online: rows == [saved] ? nil : "codex-app-server", managed_billing: false,
                                        stored_keys: ["openai-api": true], verified_local: ["ollama-local": ["chat:7b"]])
        let header = ready ? #""state":"ready","recommended":"ollama-local""# : #""state":"no_model""#
        let wire = #"{"schema_version":1,\#(header),"connections":[\#(rows.joined(separator: ","))]}"#
        return try ModelConnectionReport(data: Data(wire.utf8), request: request,
                                         answered: answered.flatMap(PlannerModelSelection.init(providerSpec:)).map {
                                             ModelReplyProof(model: $0, sessionID: session)
                                         }, sessionID: session)
    }

    @Test func recommendationsRequireMatchingEvidence() throws {
        let key = try decode([saved])
        #expect(!key.hasUsableModel)
        #expect(key.recommended?.keyStored == true)
        #expect(key.working == nil)
        let check = try decode([local, plan, saved], ready: true, answered: "ollama:other")
        #expect(check.recommended?.needsCreditAgreement == true)
        #expect(check.working == nil)
        let answer = try decode([local, plan, saved], ready: true, answered: "ollama:chat:7b")
        #expect(answer.working?.providerSpec == "ollama:chat:7b")
        #expect(answer.recommended?.local == true)
    }

    @Test func rejectsForgedOrMismatchedSelections() {
        for row in [local.replacingOccurrences(of: "ollama:", with: "fake:"),
                    local.replacingOccurrences(of: "chat:7b", with: "other"),
                    local.replacingOccurrences(of: "ready", with: "unsupported")] {
            #expect(throws: ModelConnectionError.self) { try decode([row], ready: true) }
        }
        #expect(throws: ModelConnectionError.self) { try decode([saved, saved]) }
        #expect(throws: ModelConnectionError.self) { try decode([plan.replacingOccurrences(of: "codex-app-server", with: "claude-code")]) }
    }

    @Test func agreementIsScopedToTheCheckedCompany() throws {
        for account in [ModelAccountCheck.codex, .antigravity, .grok] {
            let row = plan.replacingOccurrences(of: "codex-app-server", with: account.rawValue)
                .replacingOccurrences(of: "OpenAI", with: account.recipient)
            let wire = #"{"schema_version":1,"state":"no_model","connections":[\#(row)]}"#
            let request = ConnectionRequest(check_online: account.rawValue, managed_billing: false,
                                            stored_keys: [:], verified_local: [:])
            let report = try ModelConnectionReport(data: Data(wire.utf8), request: request, answered: nil, sessionID: session)
            #expect(report.recommended?.needsCreditAgreement == true)
            #expect(report.recommended?.selection == nil)
            let approved = ConnectionRequest(check_online: account.rawValue, managed_billing: true,
                                             stored_keys: [:], verified_local: [:])
            let ready = row.replacingOccurrences(of: "billing_unverified", with: "ready")
                .replacingOccurrences(of: #""usable":false"#, with: #""usable":true,"provider_spec":"\#(account.rawValue):chat""#)
            let result = #"{"schema_version":1,"state":"ready","recommended":"\#(account.rawValue)","connections":[\#(ready)]}"#
            #expect(throws: ModelConnectionError.invalidReport) {
                try ModelConnectionReport(data: Data(result.utf8), request: request, answered: nil, sessionID: session)
            }
            let connected = try ModelConnectionReport(data: Data(result.utf8), request: approved, answered: nil, sessionID: session)
            #expect(connected.recommended?.selection?.routeID == account.rawValue)
            #expect(connected.working == nil)
        }
    }

    @Test func claudeRequiresAnExplicitAPIChoice() throws {
        let api = saved.replacingOccurrences(of: "openai-api", with: "anthropic-api")
            .replacingOccurrences(of: "OpenAI", with: "Anthropic")
            .replacingOccurrences(of: "[]", with: #"["chat"]"#)
        let wire = #"{"schema_version":1,"state":"no_model","connections":[\#(api)]}"#
        let request = ConnectionRequest(check_online: nil, managed_billing: false, stored_keys: ["anthropic-api": true],
                                        verified_local: [:], saved_api_model: "anthropic:chat")
        let report = try ModelConnectionReport(data: Data(wire.utf8), request: request, answered: nil, sessionID: session)
        #expect(report.recommended == nil)
        #expect(report.working == nil)
        #expect(report.connections.first?.keyStored == true)
        let model = PlannerModelSelection(routeID: "anthropic", modelID: "chat")
        let revision = UUID()
        let checked = try ModelConnectionReport(data: Data(wire.utf8), request: request,
                                                answered: ModelReplyProof(model: model, sessionID: session, keyRevision: revision),
                                                sessionID: session, keyRevision: revision)
        #expect(checked.working == model)
        #expect(checked.recommended == nil)
    }

    @Test func savedKeyNeedsCurrentSessionAndExactAnsweredModel() throws {
        let row = saved.replacingOccurrences(of: "[]", with: #"["chat","other"]"#)
        let wire = #"{"schema_version":1,"state":"no_model","connections":[\#(row)]}"#
        let request = ConnectionRequest(check_online: nil, managed_billing: false, stored_keys: ["openai-api": true],
                                        verified_local: [:], saved_api_model: "openai:chat")
        let model = PlannerModelSelection(routeID: "openai", modelID: "chat")
        let revision = UUID()
        let proof = ModelReplyProof(model: model, sessionID: session, keyRevision: revision)
        let other = ModelReplyProof(model: .init(routeID: "openai", modelID: "other"), sessionID: session, keyRevision: revision)
        for evidence in [nil, other, ModelReplyProof(model: model, sessionID: UUID(), keyRevision: revision), proof] {
            let report = try ModelConnectionReport(data: Data(wire.utf8), request: request,
                                                   answered: evidence, sessionID: session, keyRevision: revision)
            #expect(report.working == (evidence == proof ? model : nil))
        }
    }

    @Test func passiveScanRejectsUnrequestedAccountResults() {
        let request = ConnectionRequest(check_online: nil, managed_billing: false, stored_keys: [:], verified_local: [:])
        for status in ModelConnection.Status.allCases {
            let row = plan.replacingOccurrences(of: "billing_unverified", with: status.rawValue)
            let wire = #"{"schema_version":1,"state":"no_model","connections":[\#(row)]}"#
            #expect(throws: ModelConnectionError.self) {
                try ModelConnectionReport(data: Data(wire.utf8), request: request, answered: nil, sessionID: session)
            }
        }
    }

    @Test func failureCodesNeverBecomeWorking() throws {
        for status in ModelConnection.Status.allCases where status != .ready {
            let row = plan.replacingOccurrences(of: "billing_unverified", with: status.rawValue)
            let report = try decode([row], answered: "codex-app-server:chat")
            #expect(report.connections.first?.code == status)
            #expect(!report.hasUsableModel)
            #expect(report.working == nil)
        }
    }

    @Test func helperReceivesOnlyRequestedMetadata() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        [ "$*" = "-m canopy_brain.connections" ] || exit 2
        [ -z "$CANOPY_OWNER_TOKEN$OPENAI_API_KEY$ANTHROPIC_API_KEY" ] || exit 3
        /bin/cat > request
        printf '%s' '{"schema_version":1,"state":"no_model","connections":[\#(saved)]}'
        """#
        try Data(script.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let service = ModelConnectionService(repoRoot: root) { $0 == "OPENAI_API_KEY" ? true : nil }
        for destination in [nil, ModelAccountCheck.codex, .grok, .antigravity] {
            let result = try await service.discover(checkOnline: destination, creditsApprovedFor: .codex)
            #expect(result.working == nil)
            let data = try Data(contentsOf: root.appendingPathComponent("request"))
            let input = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(input["check_online"] as? String == destination?.rawValue)
            #expect(input["stored_keys"] as? [String: Bool] == ["openai-api": true])
            #expect(input["managed_billing"] as? Bool == (destination == .codex))
        }
    }
}

extension ModelConnectionTests {
    @Test func searchPathNeverFallsBackToCurrentDirectory() {
        #expect(PlannerProviderUtility.searchPath(".::relative") == "/usr/bin:/bin")
        #expect(PlannerProviderUtility.searchPath(":/one:bin:/two") == "/one:/two")
    }

    @Test func exhaustedPlanDoesNotPromotePaidKey() throws {
        let exhausted = plan.replacingOccurrences(of: "billing_unverified", with: "limit_reached")
            .replacingOccurrences(of: #""models":"#, with: #""reset_at":1800000000,"models":"#)
        let report = try decode([exhausted, saved])
        #expect(report.recommended == nil)
        #expect(report.connections.first?.resetAt == 1800000000)
        #expect(report.connections.last?.keyStored == true)
    }

    @Test func helperExitingBeforeReadDoesNotCrashApp() throws {
        let process = Process()
        let input = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        process.standardInput = input
        try process.run()
        process.waitUntilExit()
        #expect(throws: ModelConnectionError.helperUnavailable) {
            try ModelConnectionService.send(Data("{}".utf8), to: input.fileHandleForWriting)
        }
    }

    @Test func helperDeadlineIsNotAnUnavailableRuntime() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appending(path: ".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexec /bin/sleep 10\n".utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        await #expect(throws: ModelConnectionError.timedOut) {
            _ = try await ModelConnectionService.run(["check": true], root: root,
                                                      module: "canopy_brain.connections", timeout: 0.2)
        }
    }

    @Test func newerScanReapsUnresponsiveHelper() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        /bin/cat >/dev/null
        if [ ! -f started ]; then
            trap '' TERM
            echo $$ > started
            exec /bin/sleep 12
        fi
        printf '%s' '{"schema_version":1,"state":"no_model","connections":[]}'
        """#
        try Data(script.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let service = ModelConnectionService(repoRoot: root) { _ in nil }
        let first = Task { try await service.discover() }
        defer { first.cancel() }
        let marker = root.appendingPathComponent("started")
        let deadline = ContinuousClock.now + .seconds(5)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let text = try String(contentsOf: marker, encoding: .utf8)
        let pid = try #require(Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)))
        let start = ContinuousClock.now
        let second = try await service.discover()
        #expect(!second.hasUsableModel)
        await #expect(throws: CancellationError.self) { try await first.value }
        #expect(ContinuousClock.now - start < .seconds(8))
        #expect(kill(pid, 0) == -1)
    }
}
