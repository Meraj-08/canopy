import Foundation
import Testing
@testable import CanopyDesktop

struct PlannerWorkflowTests {
    private func encode(_ text: String, finish: String = "stop") throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["content": text], "finish_reason": finish]]
        ])
    }

    @Test func preserveReviewedMultilineProposal() throws {
        let proposal = "कैलकुलेटर खोलो\nInspect it\nDraft in TextEdit: नमस्ते then open Safari\nSave result as PDF\nInspect Preview"
        let wire = proposal.replacingOccurrences(of: "\n", with: "\r\n") + "\r\n"
        let reviewed = try LocalPlanner.validated(encode(wire))
        #expect(reviewed == proposal)
        #expect(try WorkflowPlan.parse(reviewed) == [
            .open(.calculator, nil), .inspect(.calculator), .draft("नमस्ते then open Safari"), .savePDF, .inspect(.preview)
        ])
    }

    @Test func documentAndLookupDataFlow() throws {
        for plan in ["Open Safari\nRead Safari", "Read Preview\nSave result to TextEdit", "टेक्स्ट एडिट पढ़ो\nपीडीएफ में सेव करो",
                     "Weather in Delhi\nSave result as PDF", "Create PDF: नमस्ते\nInspect it"] {
            #expect(try LocalPlanner.validated(encode(plan)) == plan)
        }
    }

    @Test func rejectsUnsupportedOrAmbiguousPlans() throws {
        for plan in ["Open Calculator\nRead Calculator", "Inspect it", "Read TextEdit\nOpen Calculator\nSave result as PDF",
                     "Create PDF: {{input}}", "Draft in TextEdit: x\u{2028}Open Notes", "\tOpen Notes", "Open Notes\r",
                     "Open Calendar\nOpen Notes\nOpen Calculator\nOpen Safari\nWeather in Pune then save result as PDF",
                     "Draft in TextEdit: " + String(repeating: "é", count: 250)] {
            let data = try encode(plan)
            #expect(throws: LocalPlanner.Failure.self) { try LocalPlanner.validated(data) }
        }
        for finish in ["length", "tool_calls", "content_filter"] {
            let data = try encode("Open Calculator", finish: finish)
            #expect(throws: LocalPlanner.Failure.self) { try LocalPlanner.validated(data) }
        }
    }

    @Test func rejectInvalidRequestsBeforeProviderAccess() throws {
        for input in [" \n ", "Hello\u{0}World", "Open {{input}}", String(repeating: "a", count: 4097)] {
            #expect(throws: LocalPlanner.Failure.self) {
                try LocalPlanner.request(input, model: "local", provider: .ollama)
            }
        }
        #expect(throws: LocalPlanner.Failure.self) {
            try LocalPlanner.request("Open Calculator", model: "a\u{0}b", provider: .studio)
        }
        let request = try LocalPlanner.request("प्रीव्यू पढ़ो\nपीडीएफ में सेव करो", model: "local", provider: .studio)
        let data = try #require(request.httpBody)
        let content = String(decoding: data, as: UTF8.self)
        #expect(content.contains("Read Preview"))
        #expect(content.contains("Save result as PDF"))
        #expect(content.contains("one per line"))
    }
}
