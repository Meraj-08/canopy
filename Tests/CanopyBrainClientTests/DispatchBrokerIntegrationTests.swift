import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct DispatchBrokerIntegrationTests {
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
