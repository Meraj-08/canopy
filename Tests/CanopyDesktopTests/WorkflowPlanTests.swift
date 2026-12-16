import Testing
@testable import CanopyDesktop

struct WorkflowPlanTests {
    @Test func mixedLanguageWorkflowResolvesEachTarget() throws {
        let text = """
        कैलकुलेटर खोलो
        Find trains from Bengaluru to Mysore
        Save result to TextEdit
        Move it right
        Open Safari left
        """
        #expect(try WorkflowPlan.parse(text) == [
            .open(.calculator, nil), .trains, .saveResult, .open(.textEdit, .right), .open(.safari, .left)
        ])
    }

    @Test func exactBodySurvivesComposition() throws {
        let body = "Hello, world! और फिर Open Safari then save result to TextEdit"
        #expect(try WorkflowPlan.parse("Draft in TextEdit: " + body + "\r\nMove it left") == [
            .draft(body), .open(.textEdit, .left)
        ])
        #expect(try WorkflowPlan.parse("Search Finder for " + body + "\nMinimize it") == [
            .native(.finder, .search(body), ""), .minimize(.finder)
        ])
    }

    @Test func saveUsesOnlyAdjacentLookup() throws {
        #expect(try WorkflowPlan.parse("Weather in Pune\nटेक्स्ट एडिट में सेव करो") == [
            .weather("Pune"), .saveResult
        ])
        #expect(throws: WorkflowPlan.Failure.missingLookup(line: 1)) {
            try WorkflowPlan.parse("Save result to TextEdit")
        }
        for middle in ["Open Safari", "Save result to TextEdit", "Draft in TextEdit: Hello"] {
            #expect(throws: WorkflowPlan.Failure.missingLookup(line: 3)) {
                try WorkflowPlan.parse("Weather in Pune\n" + middle + "\nSave result to TextEdit")
            }
        }
    }

    @Test func refuseTooManyExpandedStepsBeforeDispatch() {
        #expect(throws: WorkflowPlan.Failure.tooManyGoals(line: 3)) {
            try WorkflowPlan.parse("""
            Open Calculator and Open Notes
            Open TextEdit and Open Safari
            Weather in Bengaluru then save result to TextEdit
            """)
        }
        #expect(throws: WorkflowPlan.Failure.tooManyGoals(line: 6)) {
            try WorkflowPlan.parse(String(repeating: "Open Notes\n", count: 6))
        }
    }

    @Test func priorAppIsScopedToNativeGoals() throws {
        #expect(try WorkflowPlan.parse("Move it left", previous: .preview) == [.open(.preview, .left)])
        #expect(try WorkflowPlan.parse("Inspect Finder\nMove it left", previous: .preview) == [
            .inspect(.finder), .open(.finder, .left)
        ])
        for command in ["Open web workspace", "Create a poster", "Play rock paper scissors", "Weather in Mumbai"] {
            #expect(throws: WorkflowPlan.Failure.missingApp(line: 2)) {
                try WorkflowPlan.parse(command + "\nMove it right", previous: .preview)
            }
        }
    }

    @Test func rejectHiddenBoundariesAndInvalidPlans() {
        for hidden in ["\r", "\u{2028}", "\u{2029}", "\u{85}", "\u{202e}", "\u{0}"] {
            #expect(throws: WorkflowPlan.Failure.invalidCharacter(line: 1)) {
                try WorkflowPlan.parse("Draft in TextEdit: Hello" + hidden + "Open Safari")
            }
        }
        #expect(throws: WorkflowPlan.Failure.unsupported(line: 4)) {
            try WorkflowPlan.parse("\nOpen Calculator\n\nSend email")
        }
        #expect(throws: WorkflowPlan.Failure.empty) { try WorkflowPlan.parse("  \n\n ") }
        #expect(throws: WorkflowPlan.Failure.tooLong) {
            try WorkflowPlan.parse(String(repeating: "a", count: 400_000))
        }
    }
}
