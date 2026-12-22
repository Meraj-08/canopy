import Foundation
import Testing
@testable import CanopyBrainClient

struct BudgetReportTests {
    private let values = #""calls":1,"input_tokens":2,"output_tokens":3,"spent_usd":0,"max_usd":2,"remaining_usd":2"#

    @Test func budgetBasis() throws {
        for basis in ["estimate", "unknown", "included in your plan", "plan, extra charges possible"] {
            let data = "{" + values + #","cost_basis":""# + basis + #""}"#
            let event = BrainServerEvent.parse(jsonString: #"{"type":"budget.update","data":\#(data)}"#)
            guard case .budgetUpdate(let report) = event else {
                Issue.record("Expected budget report")
                continue
            }
            #expect(report.costBasis?.rawValue == basis)
        }
    }

    @Test func activeBudgetFailureStopsOnlyTheBoundSession() {
        for packet in ["{}", "null", "{"+values + #","cost_basis":"unsupported"}"#,
                       "{" + values.replacingOccurrences(of: #""calls":1"#, with: #""calls":-1"#) + "}"] {
            for kind in ["budget.update", "budget.report"] {
                let message = #"{"session":"bound","type":"\#(kind)","data":\#(packet)}"#
                #expect(BrainServerEvent.parse(jsonString: message, expectedSession: "bound") == .invalidBudget)
                #expect(BrainServerEvent.parse(jsonString: message, expectedSession: "other") == nil)
            }
        }
    }
}
