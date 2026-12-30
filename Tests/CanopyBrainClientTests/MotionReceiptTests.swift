import Foundation
import Testing
@testable import CanopyBrainClient

struct MotionReceiptTests {
    static let raw = #"{"type":"task.updated","session":"ss","data":{"route":"planner","provider":"local:fixture","task":{"task_id":"task_12345678","mode":"drive","commands_dispatched":1,"commands_verified":0,"status":"failed","summary":"Stopped"},"results":[{"cmd_id":"move-task_12345678-c","status":"failed","ok":false,"dispatch_certainty":"not_sent","dispatched":true,"retryable":false,"reason":"Stopped"}]}}"#

    @Test func terminalRetainsCorrelation() throws {
        let event = try #require(BrainServerEvent.parse(jsonString: Self.raw, expectedSession: "ss"))
        #expect(event.lifecycleEvent == .taskUpdated(status: "failed", summary: "Stopped"))
        guard case .plannerResult(_, _, let receipt?) = event else {
            Issue.record("Lost terminal correlation")
            return
        }
        #expect(receipt.command == "move-task_12345678-c")
        #expect(receipt.session == "ss")
        #expect(BrainServerEvent.parse(jsonString: Self.raw, expectedSession: "other") == nil)
    }

    @Test func malformedOrUnboundReceiptsRemainOrdinaryFailures() {
        let failed = BrainServerEvent.plannerResult(status: "failed", summary: "Stopped")
        #expect(BrainServerEvent.parse(jsonString: Self.raw) == failed)
        for (old, new) in [
            ("move-task_12345678-c", "move-task_87654321-c"),
            (#""task_id":"task_12345678""#, #""task_id":"CB02E211-B4D1-4E2F-AF6C-51719983791C""#),
            ("not_sent", "possibly_sent"), ("not_sent", "dispatched"), ("not_sent", "observed_effect"),
            (#""retryable":false"#, #""retryable":true"#), (#""ok":false"#, #""ok":0"#),
            (#""dispatched":true"#, #""partial_change":true,"dispatched":true"#),
            (#""results":["#, #""results":[{},"#), ("drive", "background"),
            (#""commands_dispatched":1"#, #""commands_dispatched":true"#)
        ] {
            let raw = Self.raw.replacingOccurrences(of: old, with: new)
            #expect(BrainServerEvent.parse(jsonString: raw, expectedSession: "ss") == failed)
        }
    }
}
