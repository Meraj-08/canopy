import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct ParagraphTransferTextTests {
    @Test func listAndAttachmentCharactersFollowExistingTextRules() throws {
        for text in ["• Item", "1. Item", "See \u{FFFC} here"] {
            #expect(ParagraphTransfer.accepts(text, protected: false))
            let written = try #require(DesktopActionExecutor.inserting(text, into: "Before ", selection: NSRange(location: 7, length: 0)))
            #expect(written == "Before " + text)
            #expect(ParagraphWrite.readback(editor: 1, focused: 1, expected: written, text: written)
                    == .verified("AX selection replacement matched"))
            #expect(ParagraphWrite.readback(editor: 1, focused: 1, expected: written, text: "Before ") == .none)
        }
        #expect(!ParagraphTransfer.accepts("•\tItem", protected: false))
    }
}
