import Testing
@testable import Canopy

struct HUDTaskTitleTests {
    @Test(arguments: [
        "Organize PR failure mail",
        "  SORT GitHub pull request failure emails for Fixture Person <fixture@example.invalid>  ",
        "Organize PR failure mail about the project named \"Fixture Project\"\nFixture subject text",
    ]) func prFailureMailUsesOnlyFixedVocabulary(_ request: String) {
        #expect(HUDTaskTitle.classify(request).rawValue == "Organize PR failure mail")
    }

    @Test func knownCommandsUseShortTitles() {
        #expect(HUDTaskTitle.classify("Organize my inbox") == .organizeMail)
        #expect(HUDTaskTitle.classify("Summarize this email from Fixture Person") == .summarizeMail)
        #expect(HUDTaskTitle.classify("Summarize the document at /tmp/Fixture-Document.txt") == .summarizeDocument)
    }

    @Test(arguments: [
        "Open Fixture Person’s workspace at https://example.invalid/fixture",
        "Do not organize PR failure mail",
        "Type ‘Organize PR failure mail’ in the document",
        "Please write this on the screen:\nOrganize PR failure mail",
        "Organize PR failure mailbox",
        "लंबे दस्तावेज़ का सारांश बनाओ",
        "",
    ]) func unknownOrQuotedCommandsNeverEchoRequestText(_ request: String) {
        #expect(HUDTaskTitle.classify(request).rawValue == "Current task")
    }
}
