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
        [ -z "$CANOPY_OWNER_TOKEN$OPENAI_API_KEY$ANTHROPIC_API_KEY$GEMINI_API_KEY" ] || exit 2
        /bin/cat > input
        [ ! -f delay ] || exec /bin/sleep 5
        /usr/bin/sed -e 's/^{/{"schema_version":1,"code":"answered",/' -f edits input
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
