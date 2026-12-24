import Foundation
import Testing
@testable import CanopyBrainClient

struct ModelReplyCheckTests {
    private let local = PlannerModelSelection(routeID: "ollama", modelID: "chat")
    private let online = PlannerModelSelection(routeID: "codex-app-server", modelID: "chat")

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let script = #"""
        #!/bin/sh
        [ "$*" = "-m canopy_brain.connection_reply" ] || exit 1
        /bin/cat > input
        [ -z "$CANOPY_OWNER_TOKEN$OPENROUTER_API_KEY" ] || exit 2
        case "$(/bin/cat input)" in
          *openai:*) expected="one::" ;;
          *anthropic:*) expected=":two:" ;;
          *gemini:*) expected="::three" ;;
          *) expected="::" ;;
        esac
        [ "$OPENAI_API_KEY:$ANTHROPIC_API_KEY:$GEMINI_API_KEY" = "$expected" ] || exit 3
        [ ! -f delay ] || exec /bin/sleep 5
        amount=0
        if [ "$expected" != "::" ]; then
            amount=0.001
            /usr/bin/grep -q '"reservation_notice":true' input || exit 4
            /usr/bin/sed 's/^{/{"schema_version":1,"reserved_usd":0.001,"code":"reserved",/' input
            printf '\n'
            if [ -f stall ]; then
                echo sent > dispatched
                exec /bin/sleep 10
            fi
        fi
        /usr/bin/sed -e 's/^{/{"schema_version":1,"reserved_usd":'"$amount"',"code":"answered",/' -f edits input
        """#
        try Data(script.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        try Data().write(to: root.appendingPathComponent("edits"))
        return root
    }

    @Test func proofRequiresAllThreeIDs() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ModelReplyCheckService(repoRoot: root)
        let session = UUID()
        let proof = try await service.check(local, sessionID: session, localOnly: true, verifiedLocal: true)
        #expect(proof.model == local)
        #expect(proof.sessionID == session)
        for edit in ["s/chat/other/", #"s/"session_id"/"old_session"/"#, #"s/"request_id"/"old_request"/"#] {
            try Data((edit + "\n").utf8).write(to: root.appendingPathComponent("edits"))
            await #expect(throws: ModelConnectionError.invalidReport) {
                _ = try await service.check(local, sessionID: session, localOnly: true, verifiedLocal: true)
            }
        }
    }

    @Test func consentPrecedesLaunch() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ModelReplyCheckService(repoRoot: root)
        func consent(_ model: PlannerModelSelection, _ recipient: String = "OpenAI",
                     _ use: Bool = true, _ sharing: Bool = true, _ billing: Bool = true) -> ModelReplyConsent {
            ModelReplyConsent(model: model, recipient: recipient, useApproved: use,
                              sharingApproved: sharing, billingApproved: billing, maxSpendUSD: 1)
        }
        for approval in [nil, consent(local), consent(online, "Google"), consent(online, "OpenAI", false),
                         consent(online, "OpenAI", true, false), consent(online, "OpenAI", true, true, false)] {
            await #expect(throws: ModelReplyCheckError.rejected("consent_required")) {
                _ = try await service.check(online, sessionID: UUID(), localOnly: false, consent: approval)
            }
        }
        await #expect(throws: ModelReplyCheckError.rejected("consent_required")) {
            _ = try await service.check(online, sessionID: UUID(), localOnly: true, consent: consent(online))
        }
        await #expect(throws: ModelReplyCheckError.rejected("local_unverified")) {
            _ = try await service.check(local, sessionID: UUID(), localOnly: true)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("input").path))
        let proof = try await service.check(online, sessionID: UUID(), localOnly: false, consent: consent(online))
        #expect(proof.model == online)
    }

    @Test func plansNeverUseTheAPIKeyBudgetOrSupplier() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ModelReplyCheckService(repoRoot: root) { _, _ in Issue.record("Unexpected key access") }
        for plan in [ModelAccountCheck.codex, .antigravity, .grok] {
            let model = PlannerModelSelection(routeID: plan.rawValue, modelID: "chat")
            let consent = ModelReplyConsent(model: model, recipient: plan.recipient, useApproved: true,
                                            sharingApproved: true, billingApproved: true, maxSpendUSD: 0)
            let proof = try await service.check(model, sessionID: UUID(), localOnly: false, consent: consent)
            #expect(proof.model == model)
            let input = try String(contentsOf: root.appendingPathComponent("input"), encoding: .utf8)
            #expect(!input.contains("max_usd"))
        }
    }

    @Test func reservationAndFailureStatusReachTheHost() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ModelReplyCheckService(repoRoot: root) { request, supply in try supply(request, "one") }
        let model = PlannerModelSelection(routeID: "openai", modelID: "chat")
        for code in ["timeout", "offline", "unverified"] {
            try Data("s/answered/\(code)/\n".utf8).write(to: root.appendingPathComponent("edits"))
            await #expect(throws: ModelReplyCheckError.rejected(code, reservedUSD: 0.001)) {
                _ = try await service.check(model, sessionID: UUID(), localOnly: false, consent: approval(model, "OpenAI"))
            }
        }
        try Data("s/answered/tools_unverified/\n".utf8).write(to: root.appendingPathComponent("edits"))
        let refusal = ModelReplyCheckError.toolsUnverified(.codex)
        #expect(refusal.code == "tools_unverified")
        #expect(refusal.localizedDescription == "Canopy can't yet confirm that Codex's own tools are off")
        await #expect(throws: refusal) {
            _ = try await service.check(online, sessionID: UUID(), localOnly: false, consent: approval(online, "OpenAI"))
        }
    }

    @Test(arguments: ["cancelled", "timeout"])
    func interruptedAPIStillReportsOneReservation(_ reason: String) async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("stall"))
        let service = ModelReplyCheckService(repoRoot: root, helperTimeout: reason == "timeout" ? 1 : 55,
                                             keyRevision: { _ in nil }, configureAPI: { request, supply in
            try supply(request, "one")
        })
        let model = PlannerModelSelection(routeID: "openai", modelID: "chat")
        let consent = approval(model, "OpenAI")
        let task = Task { try await service.check(model, sessionID: UUID(), localOnly: false, consent: consent) }
        defer { task.cancel() }
        let marker = root.appendingPathComponent("dispatched")
        let deadline = ContinuousClock.now + .seconds(3)
        while !FileManager.default.fileExists(atPath: marker.path), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(FileManager.default.fileExists(atPath: marker.path))
        if reason == "cancelled" { task.cancel() }
        await #expect(throws: ModelReplyCheckError.rejected(reason, reservedUSD: 0.001)) {
            _ = try await task.value
        }
    }

    @Test func supersededCheckCannotReturnProof() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ModelReplyCheckService(repoRoot: root)
        try Data().write(to: root.appendingPathComponent("delay"))
        let pending = Task { try await service.check(local, sessionID: UUID(), localOnly: true, verifiedLocal: true) }
        for _ in 0..<100 {
            if FileManager.default.fileExists(atPath: root.appendingPathComponent("input").path) { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await service.cancel()
        await #expect(throws: CancellationError.self) { _ = try await pending.value }
    }
}

extension ModelReplyCheckTests {
    private func approval(_ model: PlannerModelSelection, _ recipient: String) -> ModelReplyConsent {
        ModelReplyConsent(model: model, recipient: recipient, useApproved: true,
                          sharingApproved: true, billingApproved: true, maxSpendUSD: 1)
    }

    @Test func authorizationMustMatchRequestAndOnlyOneAccount() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let model = PlannerModelSelection(routeID: "openai", modelID: "gpt-6.2-sol")
        let consent = approval(model, "OpenAI")
        let cases: [ModelReplyCheckService.ConfigureAPI?] = [
            nil,
            { _, _ in throw CocoaError(.fileReadNoPermission) },
            { _, _ in },
            { request, supply in try supply(request, "") },
            { request, supply in
                try supply(request, "one")
                try? supply(request, "two")
            },
            { request, supply in
                try supply(request, "one")
                throw CocoaError(.fileReadNoPermission)
            },
            { request, supply in
                try supply(ModelReplyAuthorization(model: request.model, account: request.account,
                                                   sessionID: request.sessionID, requestID: UUID()), "one")
            },
            { request, supply in
                try supply(ModelReplyAuthorization(model: request.model, account: .gemini,
                                                   sessionID: request.sessionID, requestID: request.requestID), "three")
            }
        ]
        for configure in cases {
            let service = ModelReplyCheckService(repoRoot: root, configureAPI: configure)
            await #expect(throws: ModelReplyCheckError.rejected("auth_required")) {
                _ = try await service.check(model, sessionID: UUID(), localOnly: false, consent: consent)
            }
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("input").path))
    }

    @Test func privacyAndBudgetPrecedeAccountAccess() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ModelReplyCheckService(repoRoot: root) { _, _ in
            Issue.record("Unexpected account access")
        }
        let model = PlannerModelSelection(routeID: "openai", modelID: "gpt-6.2-sol")
        for cap in [0.0, -1.0, .infinity, .nan] {
            let consent = ModelReplyConsent(model: model, recipient: "OpenAI", useApproved: true,
                                            sharingApproved: true, billingApproved: true, maxSpendUSD: cap)
            await #expect(throws: ModelReplyCheckError.rejected("budget_exceeded")) {
                _ = try await service.check(model, sessionID: UUID(), localOnly: false, consent: consent)
            }
        }
        await #expect(throws: ModelReplyCheckError.rejected("consent_required")) {
            _ = try await service.check(model, sessionID: UUID(), localOnly: true, consent: approval(model, "OpenAI"))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("input").path))
    }

    @Test func onlySelectedAccountReachesEachHelper() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let store: [ModelReplyAccount: String] = [.openai: "one", .anthropic: "two", .gemini: "three"]
        let session = UUID()
        let service = ModelReplyCheckService(repoRoot: root) { request, supply in
            guard request.sessionID == session, let value = store[request.account] else {
                throw CocoaError(.fileReadNoPermission)
            }
            try supply(request, value)
        }
        for (provider, name, recipient) in [("openai", "gpt-6.2-sol", "OpenAI"),
                                            ("anthropic", "claude-sonnet-5-6", "Anthropic"),
                                            ("gemini", "gemini-3.5-flash-lite", "Google")] {
            let model = PlannerModelSelection(routeID: provider, modelID: name)
            let proof = try await service.check(model, sessionID: session, localOnly: false,
                                                consent: approval(model, recipient))
            #expect(proof.model == model)
            #expect(proof.reservedUSD == 0.001)
        }
        _ = try await service.check(local, sessionID: session, localOnly: true, verifiedLocal: true)
        _ = try await service.check(online, sessionID: session, localOnly: false, consent: approval(online, "OpenAI"))
    }
}

extension ModelReplyCheckTests {
    private final class Calls: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func record() { lock.withLock { count += 1 } }
        var total: Int { lock.withLock { count } }
    }

    @Test func directServicesRejectMissingOrRedirectedRuntimeBeforeAccountAccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let python = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: python.deletingLastPathComponent(), withIntermediateDirectories: true)
        let presence = Calls(), supplier = Calls()
        let discovery = ModelConnectionService(repoRoot: root) { _ in
            presence.record()
            return false
        }
        let check = ModelReplyCheckService(repoRoot: root) { _, _ in supplier.record() }
        let model = PlannerModelSelection(routeID: "openai", modelID: "gpt-6.2-sol")
        for target in [nil, "/usr/bin/env", "/bin/sh"] {
            if let target {
                try FileManager.default.createSymbolicLink(atPath: python.path, withDestinationPath: target)
            }
            await #expect(throws: ModelConnectionError.helperUnavailable) {
                _ = try await discovery.discover()
            }
            await #expect(throws: ModelConnectionError.helperUnavailable) {
                _ = try await check.check(model, sessionID: UUID(), localOnly: false, consent: approval(model, "OpenAI"))
            }
            if target != nil { try FileManager.default.removeItem(at: python) }
        }
        #expect(presence.total == 0)
        #expect(supplier.total == 0)
    }

    @Test func directAPIUsesOneSupplierWithBundledOrLinkedVenvRuntime() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let python = root.appendingPathComponent(".venv/bin/python3")
        let versioned = root.appendingPathComponent("python3.12")
        try FileManager.default.moveItem(at: python, to: versioned)
        try FileManager.default.createSymbolicLink(at: python, withDestinationURL: versioned)
        let supplier = Calls()
        let service = ModelReplyCheckService(repoRoot: root) { request, supply in
            supplier.record()
            try supply(request, "one")
        }
        let model = PlannerModelSelection(routeID: "openai", modelID: "gpt-6.2-sol")
        let consent = approval(model, "OpenAI")
        _ = try await service.check(model, sessionID: UUID(), localOnly: false, consent: consent)
        #expect(supplier.total == 1)
        let bundled = root.appendingPathComponent("python/bin/python3")
        try FileManager.default.createDirectory(at: bundled.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: versioned, to: bundled)
        _ = try await service.check(model, sessionID: UUID(), localOnly: false, consent: consent)
        #expect(supplier.total == 2)
    }

    @Test func runtimeRemovedDuringSupplyCannotFallBack() async throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = ModelReplyCheckService(repoRoot: root) { request, supply in
            try FileManager.default.removeItem(at: root.appendingPathComponent(".venv/bin/python3"))
            try supply(request, "one")
        }
        let model = PlannerModelSelection(routeID: "openai", modelID: "gpt-6.2-sol")
        await #expect(throws: ModelConnectionError.helperUnavailable) {
            _ = try await service.check(model, sessionID: UUID(), localOnly: false, consent: approval(model, "OpenAI"))
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("input").path))
    }
}
