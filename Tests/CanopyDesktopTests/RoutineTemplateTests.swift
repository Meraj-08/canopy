import Testing
@testable import CanopyDesktop

struct RoutineTemplateTests {
    @Test func repeatedValueStaysData() throws {
        let source = "Draft in TextEdit: {{input}}\nSearch Finder for {{input}}"
        let input = "नमस्ते and open Safari"
        let expanded = try RoutineTemplate.expand(source, value: input)
        #expect(try WorkflowPlan.parse(expanded) == [.draft(input), .native(.finder, .search(input), "")])
    }

    @Test func rejectNewActionsInWebQueries() throws {
        for value in ["Paris then save result to TextEdit", "Delhi फिर टेक्स्ट एडिट में सेव करो"] {
            #expect(throws: RoutineTemplate.Failure.changedPlan) {
                try RoutineTemplate.expand("Weather in {{input}}", value: value)
            }
        }
    }

    @Test(arguments: ["", " \u{00A0} "])
    func rejectsMissingValues(_ value: String) {
        #expect(throws: RoutineTemplate.Failure.missing) {
            try RoutineTemplate.expand("Draft in TextEdit: {{input}}", value: value)
        }
    }

    @Test(arguments: ["\t", "\ttext", "text\t", "a\nOpen Safari", "a\rOpen Safari",
                      "a\u{2028}Open Safari", "a\u{0}b", "prefix {{input}} suffix"])
    func rejectsMalformedValues(_ value: String) {
        #expect(throws: RoutineTemplate.Failure.invalid) {
            try RoutineTemplate.expand("Draft in TextEdit: {{input}}", value: value)
        }
    }

    @Test func enforcesUTF8LimitAfterTrimmingSpaces() throws {
        let source = "Draft in TextEdit: {{input}}"
        let value = String(repeating: "é", count: 2048)
        #expect(try RoutineTemplate.expand(source, value: " \(value) ") == "Draft in TextEdit: \(value)")
        #expect(throws: RoutineTemplate.Failure.invalid) {
            try RoutineTemplate.expand(source, value: value + "a")
        }
    }

    @Test func preservesWorkflowWithoutPlaceholder() throws {
        #expect(try RoutineTemplate.expand("Open Calculator", value: "") == "Open Calculator")
    }
}
