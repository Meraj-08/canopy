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

    @Test func preventNewLinesAndEmptyValues() throws {
        for value in ["", " ", "a\nOpen Safari", "a\rOpen Safari", "{{input}}", "a\u{2028}Open Safari"] {
            #expect(throws: RoutineTemplate.Failure.self) {
                try RoutineTemplate.expand("Draft in TextEdit: {{input}}", value: value)
            }
        }
        #expect(try RoutineTemplate.expand("Open Calculator", value: "") == "Open Calculator")
    }
}
