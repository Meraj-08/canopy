import Testing
@testable import CanopyDesktop

struct DocumentWorkflowTests {
    @Test func readerTargetsAndReferences() throws {
        for (request, app) in [("Read TextEdit", MacApp.textEdit), ("Read text edit", .textEdit),
                               ("टेक्स्ट एडिट पढ़ो", .textEdit), ("प्रीव्यू पढ़ो", .preview),
                               ("READ PREVIEW", .preview), ("Read Finder", .finder), ("Read Mail", .mail),
                               ("Read Safari", .safari), ("Read Chrome", .chrome), ("Read Notes", .notes),
                               ("Read Calendar", .calendar), ("Read Numbers", .numbers), ("Read Excel", .excel)] {
            #expect(try WorkflowPlan.parse(request + "\nInspect it") == [.read(app), .inspect(app)])
        }
    }

    @Test func documentReadsAreRestrictedToNamedApps() {
        for text in ["Read Calculator", "Read it", "Read /tmp/report.pdf",
                     "Read TextEdit then open Safari", "Read Preview then save result as PDF"] {
            #expect(throws: WorkflowPlan.Failure.unsupported(line: 1)) {
                try WorkflowPlan.parse(text, previous: .preview)
            }
        }
    }

    @Test func adjacentResultsBindToTheOutputApp() throws {
        #expect(try WorkflowPlan.parse("Draft in TextEdit: नमस्ते\nSave result as PDF\nInspect it") ==
                [.draft("नमस्ते"), .savePDF, .inspect(.preview)])
        #expect(try WorkflowPlan.parse("Read Preview\nSave result to TextEdit\nSave result as PDF") ==
                [.read(.preview), .saveResult, .savePDF])
        #expect(try WorkflowPlan.parse("टेक्स्ट एडिट पढ़ो\nपीडीएफ में सेव करो") ==
                [.read(.textEdit), .savePDF])
        #expect(try WorkflowPlan.parse("प्रीव्यू पढ़ो\nटेक्स्ट एडिट में सेव करो\nInspect it") ==
                [.read(.preview), .saveResult, .inspect(.textEdit)])
    }

    @Test func directWebExportAndDraftExport() throws {
        #expect(try WorkflowPlan.parse("Weather in Delhi then save result as PDF") ==
                [.weather("Delhi"), .savePDF])
        #expect(try WorkflowPlan.parse("बेंगलुरु से मैसूर की ट्रेन खोजो फिर पीडीएफ में सेव करो") ==
                [.trains, .savePDF])
        #expect(try WorkflowPlan.parse("Find trains from Bengaluru to Mysore\nSave result to TextEdit\nSave result as PDF") ==
                [.trains, .saveResult, .savePDF])
    }

    @Test func unrelatedOrStaleResultsCannotBeExported() {
        for (source, line) in [("Save result as PDF", 1), ("Open TextEdit\nSave result as PDF", 2),
                               ("Read Preview\nInspect Preview\nSave result as PDF", 3),
                               ("Create PDF: Hello\nSave result as PDF", 2),
                               ("Draft in TextEdit: Hi\nSave result to TextEdit", 2),
                               ("Weather in Delhi then save result as PDF\nSave result as PDF", 2),
                               ("Draft in TextEdit: Hello\nOpen Calculator\nपीडीएफ में सेव करो", 3)] {
            #expect(throws: WorkflowPlan.Failure.missingLookup(line: line)) {
                try WorkflowPlan.parse(source, previous: .textEdit)
            }
        }
    }

    @Test func pdfAndDraftDataRemainLiteral() throws {
        let text = "नमस्ते, Open Safari and Read Preview then save result as PDF"
        #expect(try WorkflowPlan.parse("पीडीएफ बनाओ " + text) == [.pdf(text)])
        #expect(try WorkflowPlan.parse("Create PDF: " + text + "\nInspect it") == [.pdf(text), .inspect(.preview)])
        #expect(try WorkflowPlan.parse("Draft in TextEdit: " + text) == [.draft(text)])
        #expect(try WorkflowPlan.parse("Search Finder for " + text) == [.native(.finder, .search(text), "")])
    }

    @Test func templateExpansionCannotIntroduceExportActions() throws {
        let source = "Create PDF: {{input}}\nInspect it"
        for value in ["Hello then save result as PDF", "नमस्ते फिर पीडीएफ में सेव करो"] {
            let expanded = try RoutineTemplate.expand(source, value: value)
            #expect(try WorkflowPlan.parse(expanded) == [.pdf(value), .inspect(.preview)])
            #expect(throws: RoutineTemplate.Failure.changedPlan) {
                try RoutineTemplate.expand("Search YouTube for {{input}}", value: value)
            }
        }
        #expect(throws: RoutineTemplate.Failure.invalid) {
            try RoutineTemplate.expand(source, value: "Title\nRead TextEdit")
        }
    }

    @Test func pdfInputUsesUTF8ByteLimit() throws {
        let body = String(repeating: "é", count: 32_768)
        #expect(try Commands.parse("Create PDF: " + body) == [.pdf(body)])
        for value in ["", "   ", body + "x", "A\u{0}B"] {
            #expect(throws: CommandError.self) { try Commands.parse("Create PDF: " + value) }
        }
    }

    @Test func inlineExportCountsAsItsOwnGoal() {
        let steps = String(repeating: "Open Calculator\n", count: 4)
        #expect(throws: WorkflowPlan.Failure.tooManyGoals(line: 5)) {
            try WorkflowPlan.parse(steps + "Weather in Delhi then save result as PDF")
        }
    }
}
