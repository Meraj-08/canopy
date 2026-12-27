import Testing
@testable import CanopyBrainClient
@testable import Canopy

struct EverydayApprovalTests {
    @Test func exactTargetAndSharedWarning() throws {
        let request = ActionConfirmation(app: "Notes", title: "Append to “Trip”?",
            detail: "Shared note or folder. Folder “Plans”", reason: "Check the target.",
            text: "Tea", everyday: true)
        let card = try #require(ApprovalCard.native(request))
        #expect(card.details.contains(.text(ApprovalText.exact(request.title), title: "Action")))
        #expect(card.details.contains(.text("Tea", title: "Text")))
        #expect(card.warnings.contains(request.detail))
        #expect(card.yes == "Allow once")
    }
}
