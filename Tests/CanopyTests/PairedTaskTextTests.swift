import Foundation
import Testing
@testable import Canopy
@testable import CanopyBrainClient

@MainActor
struct PairedTaskTextTests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"] != nil))
    func authenticatedSwiftChoicesReachOnlyMatchingPythonRequests() async throws {
        let python = try #require(ProcessInfo.processInfo.environment["CANOPY_TEST_BRAIN_PYTHON"])
        let name = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: name))
        let root = URL.temporaryDirectory.appending(path: name)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: name)
            try? fm.removeItem(at: root)
        }
        defaults.set(false, forKey: "canopy.localOnly")
        defaults.set(true, forKey: "canopy.subscriptionAllowCloud")
        let session = LiveSessionController(defaults: defaults, foreground: { nil },
                                            conversations: ConversationStore(inMemory: true))
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let child = Process()
        child.executableURL = URL(fileURLWithPath: python)
        child.environment = ["HOME": root.path]
        child.currentDirectoryURL = root
        child.arguments = ["-I", "-B", repo.appending(path: "brain/tests/swift_task_text.py").path]
        try child.run()
        defer {
            if child.isRunning { child.terminate() }
            child.waitUntilExit()
        }
        let portFile = root.appending(path: "port")
        for _ in 0..<400 where child.isRunning && !fm.fileExists(atPath: portFile.path) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let port = try String(contentsOf: portFile, encoding: .utf8)
        let url = try #require(URL(string: "ws://127.0.0.1:\(port)/v1/session"))
        let gemini = PlannerModelSelection(routeID: "gemini", modelID: "gemini-3.5-flash-lite")
        let plan = PlannerModelSelection(routeID: "antigravity-acp", modelID: "model")
        @MainActor func choose(_ model: PlannerModelSelection, _ enabled: Bool) throws {
            session.persistPlannerModel(model)
            let choice = try #require(ModelTextChoice(model: model, company: "Google", sendNamesAndText: enabled))
            try #require(session.saveTextChoice(choice, revision: session.sharingRevision))
        }
        @MainActor func send(_ providers: [String]) async {
            let client = BrainConnection(url: url, ownerToken: String(repeating: "offline-fixture-", count: 3))
            // The peer closes after collecting session.create, before any client task.
            try? await client.connect(localOnly: false, integrationMode: .canopyUsesPlanner,
                                     expectedProviders: providers, taskText: session.taskTextPermission)
        }
        try choose(gemini, false)
        await send([gemini.providerSpec])
        try choose(gemini, true)
        await send([gemini.providerSpec])
        await send(["openai:gpt-4o-mini"])
        await send([gemini.providerSpec, gemini.providerSpec])
        session.plannerPrivacyChanged()
        await send([gemini.providerSpec])
        try choose(plan, true)
        await send([plan.providerSpec])
        await send([plan.providerSpec])
        for _ in 0..<1100 where child.isRunning { try await Task.sleep(for: .milliseconds(20)) }
        try #require(!child.isRunning)
        #expect(child.terminationStatus == 0)
        #expect(fm.fileExists(atPath: root.appending(path: "passed").path))
    }
}
