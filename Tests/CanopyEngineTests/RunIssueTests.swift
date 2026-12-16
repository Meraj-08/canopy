import Foundation
import Testing
@testable import CanopyEngine

@MainActor
struct RunIssueTests {
    struct LookupError: ClassifiedIssue, LocalizedError {
        let runIssue = RunIssue.webHumanCheck
        var errorDescription: String? { "Private page https://example.com/private" }
    }

    final class Lookup: Goal {
        let title = "Private lookup"
        var called = false
        func observe(previousEvidence: String?) async throws -> Observation {
            if called { throw LookupError() }
            return .ready(id: "go", label: "Private query")
        }
        func dispatch(_ id: String) async throws { called = true }
    }

    @Test func codePersistsWithoutErrorMessage() async throws {
        let run = await ExecutionEngine().execute([Lookup()])
        #expect(run.phase == .uncertain)
        #expect(run.issue == .webHumanCheck)
        let data = try JSONEncoder().encode(RunReceipt(run))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("Private") && !text.contains("example.com"))
        let restored = try JSONDecoder().decode(RunReceipt.self, from: data)
        #expect(restored.issue == .webHumanCheck)
    }

    @Test func noActionsWhenBudgetExhausted() async {
        let run = await ExecutionEngine(limits: Limits(actions: 0)).execute([Lookup()])
        #expect(run.phase == .blocked)
        #expect(run.issue == .budget)
        #expect(run.actions == 0)
    }
}
