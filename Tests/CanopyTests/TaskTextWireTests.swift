import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct TaskTextWireTests {
    @Test func privacyCancelsConnectionAndRevokesChoice() throws {
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(false, forKey: "canopy.localOnly")
        let session = LiveSessionController(defaults: defaults, foreground: { nil }, conversations: ConversationStore(inMemory: true))
        let model = PlannerModelSelection(routeID: "gemini", modelID: "fixture")
        session.persistPlannerModel(model)
        let choice = try #require(ModelTextChoice(model: model, company: "Google", sendNamesAndText: true))
        #expect(session.saveTextChoice(choice, revision: session.sharingRevision))
        let revision = session.sharingRevision
        #expect(session.taskTextPermission != nil)
        let pending = Task<Void, Error> { try await Task.sleep(for: .seconds(5)) }
        defer { pending.cancel() }
        session.connectionAttempt = pending
        session.plannerPrivacyChanged()
        #expect(session.connectionAttempt == nil && pending.isCancelled)
        #expect(session.activeTextChoice == nil && session.taskTextPermission == nil)
        #expect(!session.saveTextChoice(choice, revision: revision))
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func onlyExactOwnerPlannerGetsTaskText() async throws {
        let python = try #require(ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"])
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: python)
        child.environment = [:]
        child.currentDirectoryURL = root
        child.arguments = ["-I", "-B", "-c", #"""
        import asyncio, websockets, json, os
        async def handle(ws):
            message = json.loads(await ws.recv())
            assert message["type"] == "session.create"
            data = message["data"]
            with open("captures", "a") as f:
                print(json.dumps({k:data[k] for k in ("task_text","screen_authorized","mic_authorized") if k in data}), file=f)
            await ws.close()
        async def main():
            async with websockets.serve(handle,"127.0.0.1",0) as server:
                with open("tmp","w") as f:
                    f.write(str(server.sockets[0].getsockname()[1]))
                os.replace("tmp","port")
                await asyncio.Future()
        asyncio.run(main())
        """#]
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        let portFile = root.appending(path: "port")
        for _ in 0..<150 where !FileManager.default.fileExists(atPath: portFile.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let port = try String(contentsOf: portFile, encoding: .utf8)
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)/v1/session"))
        let model = PlannerModelSelection(routeID: "openai", modelID: "fixture")
        let grant = try #require(TaskTextPermission(model: model))
        for scenario in ["on", "off", "other", "fallback", "local", "external", "hint", "anonymous", "invalid"] {
            let token = scenario == "invalid" ? "short" : String(repeating: "a", count: 64)
            let client = BrainConnection(url: url, ownerToken: scenario == "anonymous" ? nil : token)
            let providers = scenario == "other" ? ["openai:other"] :
                (scenario == "fallback" ? [model.providerSpec, "openai:other"] : [model.providerSpec])
            // Fixture closes immediately after capturing the initial envelope.
            try? await client.connect(localOnly: scenario == "local",
                integrationMode: scenario == "external" ? .externalAgentUsesCanopy : .canopyUsesPlanner,
                expectedProviders: providers, taskText: scenario == "off" ? nil : grant, writtenHintOnly: scenario == "hint")
        }
        let captures = try String(contentsOf: root.appending(path: "captures"), encoding: .utf8).split(separator: "\n")
        try #require(captures.count == 9)
        for (index, line) in captures.enumerated() {
            let data = try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
            #expect(data["screen_authorized"] as? Bool == false)
            #expect(data["mic_authorized"] as? Bool == false)
            if index == 0 {
                let text = try #require(data["task_text"] as? [String: Any])
                #expect(text.count == 3 && text["provider"] as? String == model.providerSpec)
                #expect(text["company"] as? String == "OpenAI" && text["send_names_and_text"] as? Bool == true)
            } else { #expect(data["task_text"] == nil) }
        }
    }
}
