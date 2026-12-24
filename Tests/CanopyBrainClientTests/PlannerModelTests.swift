import Foundation
import Testing
@testable import CanopyBrainClient

struct PlannerModelTests {
    @Test func migratedChainsNeverMoveFromAPlanToAKey() {
        for route in ["codex-app-server", "codex-acp", "grok-acp", "antigravity-acp"] {
            let plan = route + ":chat"
            #expect(PlannerModelSelection.runtimeChain(plan + ",openai:paid") == plan)
        }
        #expect(PlannerModelSelection.runtimeChain("fake:demo,anthropic:paid") == "")
        #expect(PlannerModelSelection.runtimeChain("claude-code:plan,anthropic:paid") == "")
        #expect(PlannerModelSelection.runtimeChain("ollama:chat:7b,fake:demo") == "ollama:chat:7b")
    }

    @Test func statusReportChecksVersionAndRouteAndDiscardsRawDetail() throws {
        let json = Data(#"{"schema_version":1,"route_id":"codex-acp","code":"ok","detail":"ignored","models":[{"id":"model-a","capabilities":["text"]}],"quota_available":true,"no_paid_fallback":true}"#.utf8)
        let report = try PlannerProviderReport.decode(json, for: "codex-acp")
        #expect(report.models.map(\.id) == ["model-a"])
        #expect(report.quotaAvailable == true)
        #expect(report.noPaidFallback)
        #expect(throws: BrainProtocolError.self) {
            try PlannerProviderReport.decode(json, for: "antigravity-acp")
        }
        let incompatible = Data(String(decoding: json, as: UTF8.self).replacingOccurrences(of: "version\":1", with: "version\":2").utf8)
        #expect(throws: BrainProtocolError.self) {
            try PlannerProviderReport.decode(incompatible, for: "codex-acp")
        }
    }

    @Test func loginUsesVersionedUtilityWithoutPassingCanopySecrets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let launcher = root.appendingPathComponent(".venv/bin/python3")
        try FileManager.default.createDirectory(at: launcher.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fixture = #"""
        #!/bin/sh
        [ "$*" = "-m canopy_brain.cli subscription login --route codex-acp --allow-cloud" ] || exit 2
        [ -z "$CANOPY_OWNER_TOKEN$OPENAI_API_KEY$ANTHROPIC_API_KEY" ] || exit 3
        printf '%s' '{"schema_version":1,"route_id":"codex-acp","code":"signed_in","models":[],"no_paid_fallback":false}'
        """#
        try Data(fixture.utf8).write(to: launcher)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: launcher.path)
        let report = try await PlannerProviderUtility.run(.login, routeID: "codex-acp", repoRoot: root)
        #expect(report.code == "signed_in")
        #expect(report.models.isEmpty)
    }

    @Test func switchesStayPendingUntilCorrelatedAndFailuresPreserveActiveModel() throws {
        let previous = try #require(PlannerModelSelection(providerSpec: "ollama:previous"))
        let next = try #require(PlannerModelSelection(providerSpec: "codex-acp:next"))
        var state = PlannerSwitchState()
        state.confirmActive(previous)
        let started = state.begin(next)
        let request = try #require(started)
        #expect(state.active == previous)
        let overlappingRequest = state.begin(previous)
        #expect(overlappingRequest == nil)
        state.finish(id: UUID())
        #expect(state.pending == request)
        state.finish(id: request.id, error: "Quota exhausted")
        #expect(state.active == previous)
        #expect(state.pending == nil)
        #expect(state.error == "Quota exhausted")

        _ = state.begin(next)
        state.disconnect()
        #expect(state.active == nil)
        #expect(state.pending == nil)
        #expect(state.error != nil)
    }

    @Test func liveModelEventsRequireCurrentSessionAndValidPayload() throws {
        let id = UUID()
        let reply = """
        {"type":"planner.model.switch.result","session":"current","data":{"request_id":"\(id)","status":"applied","provider":"ollama:model:tag"}}
        """
        let model = try #require(PlannerModelSelection(providerSpec: "ollama:model:tag"))
        #expect(model.modelID == "model:tag")
        #expect(BrainServerEvent.parse(jsonString: reply, expectedSession: "current") ==
                .plannerModelSwitch(id: id, status: "applied", model: model, code: nil))
        #expect(BrainServerEvent.parse(jsonString: reply, expectedSession: "previous") == nil)
        #expect(BrainServerEvent.parse(jsonString: reply.replacingOccurrences(of: model.providerSpec, with: "invalid")) == nil)

        let active = #"{"type":"planner.model.active","session":"current","data":{"provider":"ollama:model:tag"}}"#
        #expect(BrainServerEvent.parse(jsonString: active, expectedSession: "current") == .plannerModelActive(model))
    }

    @Test func selectedRouteRejectsMissingReorderedOrAdditionalFallbacks() throws {
        let selected = ["codex-acp:chosen", "antigravity-acp:backup"]
        for reported in [[], [selected[0]], Array(selected.reversed()), selected + ["openai:paid"]] {
            #expect(throws: BrainProtocolError.self) {
                try BrainConnection.validateRouteEcho(
                    data: ["providers": reported], sessionID: "test", requestedMaxSpendUSD: nil,
                    requestedLocalOnly: nil, expectedRouteDigest: nil, expectedProviders: selected
                )
            }
        }
        let exact = try BrainConnection.validateRouteEcho(
            data: ["providers": selected], sessionID: "test", requestedMaxSpendUSD: nil,
            requestedLocalOnly: nil, expectedRouteDigest: nil, expectedProviders: selected
        )
        #expect(exact.providers == selected)
    }

    @Test func subscriptionFlagsRequireExplicitLaunchPreferences() throws {
        let root = URL(fileURLWithPath: "/tmp/canopy-test-repo")
        let legacy = try BrainProcessManager.makeLaunchPlan(repoRoot: root)
        #expect(!legacy.arguments.contains("--subscription-allow-cloud"))
        #expect(!legacy.arguments.contains("--subscription-allow-fallback"))

        let subscription = try BrainProcessManager.makeLaunchPlan(
            repoRoot: root, providerChain: "codex-acp:example", subscriptionAllowCloud: true
        )
        #expect(subscription.arguments.contains("--subscription-allow-cloud"))
        #expect(!subscription.arguments.contains("--subscription-allow-fallback"))
    }
}
