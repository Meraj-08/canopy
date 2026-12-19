import Foundation
import Testing
@testable import CanopyBrainClient

struct RouteAndBudgetHandshakeTests {
    @Test func launchPlanIncludesMaxCostAndLocalOnly() throws {
        let root = URL(fileURLWithPath: "/tmp/canopy-test-repo")
        let plan = try BrainProcessManager.makeLaunchPlan(
            repoRoot: root,
            host: "127.0.0.1",
            port: 8765,
            providerChain: "ollama:qwen2.5-vl",
            maxSpendUSD: 1.25,
            localOnly: true
        )
        #expect(plan.maxSpendUSD == 1.25)
        #expect(plan.localOnly == true)
        #expect(plan.arguments.contains("--max-cost"))
        #expect(plan.arguments.contains("1.250000"))
        #expect(plan.arguments.contains("--local-only"))
    }

    @Test func routeEchoValidatesCapLocalOnlyAndDigest() throws {
        let reply: [String: Any] = [
            "max_spend_usd": 1.25,
            "local_only": true,
            "integration_mode": "canopy_uses_planner",
            "route_digest": "abc123",
            "providers": ["ollama:qwen2.5-vl"],
        ]
        let hs = try BrainConnection.validateRouteEcho(
            data: reply,
            sessionID: "sess_1",
            requestedMaxSpendUSD: 1.25,
            requestedLocalOnly: true,
            expectedRouteDigest: "abc123"
        )
        #expect(hs.sessionID == "sess_1")
        #expect(hs.maxSpendUSD == 1.25)
        #expect(hs.localOnly == true)
        #expect(hs.routeDigest == "abc123")
        #expect(hs.providers == ["ollama:qwen2.5-vl"])

        // Mismatched route digest rejected
        #expect(throws: BrainProtocolError.self) {
            try BrainConnection.validateRouteEcho(
                data: reply,
                sessionID: "sess_1",
                requestedMaxSpendUSD: 1.25,
                requestedLocalOnly: true,
                expectedRouteDigest: "different_digest"
            )
        }

        // Higher echoed spend cap rejected
        #expect(throws: BrainProtocolError.self) {
            try BrainConnection.validateRouteEcho(
                data: reply,
                sessionID: "sess_1",
                requestedMaxSpendUSD: 0.50,
                requestedLocalOnly: true,
                expectedRouteDigest: nil
            )
        }

        // Missing local_only acknowledgment rejected
        var nonLocalReply = reply
        nonLocalReply["local_only"] = false
        #expect(throws: BrainProtocolError.self) {
            try BrainConnection.validateRouteEcho(
                data: nonLocalReply,
                sessionID: "sess_1",
                requestedMaxSpendUSD: 1.25,
                requestedLocalOnly: true,
                expectedRouteDigest: nil
            )
        }
    }

    @Test func integrationModesAreDistinct() {
        #expect(BrainIntegrationMode.canopyUsesPlanner != BrainIntegrationMode.externalAgentUsesCanopy)
        #expect(BrainIntegrationMode.canopyUsesPlanner.title == "Canopy uses a planner")
        #expect(BrainIntegrationMode.externalAgentUsesCanopy.title == "External agent uses Canopy")
    }
}
