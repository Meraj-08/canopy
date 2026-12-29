import CanopyBrainClient
import Foundation
import Testing
@testable import Canopy

@MainActor
struct LocalModelRestartTests {
    @Test func failedExecutionKeepsTheSavedModelAndProtectsItAfterRelaunch() async throws {
        let mac = TestMac()
        defer { mac.erase() }
        func launch() -> TestMac.Run {
            mac.launch(voiceChoice: VoiceChoice(defaults: mac.defaults, environment: [:],
                                               helper: nil, listMicrophones: { [] }))
        }
        let run = launch()
        await run.connections.look().value
        let initial = "ollama:qwen3-vl:8b"
        let first = try #require(run.connections.use(initial, agreed: false))
        await first.value
        #expect(run.session.preferredPlannerModel?.providerSpec == initial)
        let second = ScriptedChecks.connection(#"{"route_id":"ollama-local","name":"Ollama","recipient":"This Mac","local":true,"installed":true,"usable":true,"code":"ready","detail":"Listed","models":["qwen3:4b"],"provider_spec":"ollama:qwen3:4b"}"#)
        mac.checks.findings = ModelFindings(connections: [second], confirmedLocal: ["ollama-local": ["qwen3:4b"]])
        mac.checks.answer = .failure(URLError(.cannotConnectToHost))
        await run.connections.look().value
        let attempt = try #require(run.connections.use("ollama:qwen3:4b", agreed: false))
        await attempt.value
        #expect(mac.checks.asked.last == "ollama:qwen3:4b")
        let restarted = launch()
        #expect(restarted.session.preferredPlannerModel?.providerSpec == initial)
        let manager = ModelManagement(connections: restarted.connections)
        #expect(manager.session === restarted.session)
        #expect(!manager.mayChange("qwen3-vl:8b"))
    }
}
