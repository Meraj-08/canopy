import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct DispatchBrokerIntegrationTests {
    @Test func verifiedAppReturnCanSpendNewIntentButCannotReplay() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let broker = try ExecutionBroker(directory: directory)
        guard case .accepted(let grant) = try broker.admit(caller: "local", request: "1", body: "goal")
        else { Issue.record("Expected a fresh grant"); return }

        func consume(_ id: String, target: String, from bundle: String) throws {
            let wire = ["cmd_id": id, "kind": "open", "args": ["target": target]] as [String: Any]
            let action = try JSONDecoder().decode(DesktopAction.self, from: JSONSerialization.data(withJSONObject: wire))
            try broker.consumeDesktopAction(grant, action: action, sessionID: "session", sourceBundle: bundle)
        }

        try consume("one", target: "TextEdit", from: "com.apple.calculator")
        broker.returned(grant, result: .success("TextEdit verified"), verifiedAppTransition: true)
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try consume("alias", target: "TextEdit", from: "com.apple.TextEdit")
        }
        try consume("two", target: "Calculator", from: "com.apple.TextEdit")
        broker.returned(grant, result: .success("Calculator verified"), verifiedAppTransition: true)
        #expect(throws: ExecutionBroker.Failure.conflict) {
            try consume("one", target: "TextEdit", from: "com.apple.calculator")
        }
        try consume("three", target: "TextEdit", from: "com.apple.calculator")
        broker.returned(grant, result: .failure("Missing readback"), verifiedAppTransition: true)
        #expect(broker.status(caller: "local", id: grant.id)?.state == .unresolved)
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try consume("four", target: "TextEdit", from: "com.apple.calculator")
        }
    }

    @Test func refusalAllowsFreshCommandButUncertainDispatchStopsGoal() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let broker = try ExecutionBroker(directory: directory)
        guard case .accepted(let grant) = try broker.admit(caller: "local", request: "1", body: "goal")
        else { Issue.record("Expected a fresh grant"); return }

        try broker.consume(grant, command: "one", body: Data([1]))
        broker.returned(grant, result: .refused("Stale reference", refresh: true))
        #expect(broker.status(caller: "local", id: grant.id)?.state == .admitted)
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try broker.consume(grant, command: "alias", body: Data([1]))
        }
        try broker.consume(grant, command: "two", body: Data([2]))
        broker.returned(grant, result: .failure("Missing readback"))
        #expect(broker.status(caller: "local", id: grant.id)?.state == .unresolved)
        #expect(throws: ExecutionBroker.Failure.revoked) {
            try broker.consume(grant, command: "three", body: Data([3]))
        }
    }
}
