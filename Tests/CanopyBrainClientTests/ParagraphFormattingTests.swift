import AppKit
import Testing
@testable import CanopyBrainClient

@MainActor
struct ParagraphFormattingTests {
    private let fontKey = NSAttributedString.Key("AXFont")
    private let text = "Synthetic paragraph"
    private let first = NSRange(location: 0, length: 9)

    private func font(_ name: String, _ size: Int = 12) -> [String: Any] {
        ["AXFontName": name, "AXFontSize": size]
    }

    @Test(arguments: ["bold", "italic", "AXBold", "AXItalic", "underline", "link", "font", "size",
                      "colour", "list", "listPrefix", "attachment", "mixed"])
    func detectsFormatting(_ kind: String) {
        let contents = NSMutableAttributedString(string: text, attributes: [fontKey: font("Helvetica")])
        switch kind {
        case "bold": contents.addAttribute(fontKey, value: font("Helvetica-Bold"), range: first)
        case "italic": contents.addAttribute(fontKey, value: font("Helvetica-Oblique"), range: first)
        case "AXBold": contents.addAttribute(.init("AXFontBold"), value: true, range: first)
        case "AXItalic":
            var italic = font("Helvetica")
            italic["AXFontItalic"] = true
            contents.addAttribute(fontKey, value: italic, range: first)
        case "underline": contents.addAttribute(.init("AXUnderline"), value: 1, range: first)
        case "link": contents.addAttribute(.init("AXLink"), value: URL(string: "https://example.invalid")!, range: first)
        case "font": contents.addAttribute(fontKey, value: font("Courier"), range: first)
        case "size": contents.addAttribute(fontKey, value: font("Helvetica", 18), range: first)
        case "colour":
            contents.addAttribute(.init("AXForegroundColor"), value: NSColor.black.cgColor,
                                  range: NSRange(location: 0, length: contents.length))
            contents.addAttribute(.init("AXForegroundColor"), value: NSColor.red.cgColor, range: first)
        case "list":
            contents.addAttribute(.init("AXListItemLevel"), value: 0, range: first)
        case "listPrefix":
            contents.addAttribute(.init("AXListItemPrefix"), value: NSAttributedString(string: "•"), range: first)
        case "attachment":
            contents.addAttribute(.init("AXAttachment"), value: "synthetic attachment", range: first)
        case "mixed":
            contents.addAttribute(fontKey, value: font("Helvetica-Bold"), range: first)
            contents.addAttribute(.init("AXUnderline"), value: 1, range: first)
            contents.addAttribute(.init("AXLink"), value: URL(string: "https://example.invalid")!, range: first)
        default: Issue.record("Unknown formatting fixture")
        }
        #expect(ParagraphFormatting.assess(contents) == .loss)
        #expect(contents.string == text)
    }

    @Test func plainAndUnreadable() {
        #expect(ParagraphFormatting.assess(nil) == .unreadable)
        #expect(ParagraphFormatting.assess(NSAttributedString(string: text)) == .plain)
        let plain = NSAttributedString(string: text, attributes: [
            fontKey: font("Helvetica"), .init("AXUnderline"): 0,
            .init("AXForegroundColor"): NSColor.black.cgColor
        ])
        #expect(ParagraphFormatting.assess(plain) == .plain)
        let unreadable = NSAttributedString(string: text, attributes: [fontKey: font("MissingFixtureFont")])
        #expect(ParagraphFormatting.assess(unreadable) == .unreadable)
    }

    @Test func appKitListAndSystemItalicUseNativeAttributes() {
        let view = NSTextView(frame: .zero)
        let range = NSRange(location: 0, length: text.utf16.count)
        let font = NSFont.systemFont(ofSize: 12)
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [.font: font]))
        #expect(ParagraphFormatting.assess(view.accessibilityAttributedString(for: range)) == .plain)

        let style = NSMutableParagraphStyle()
        style.textLists = [NSTextList(markerFormat: .disc, options: 0)]
        view.textStorage?.setAttributedString(NSAttributedString(
            string: text, attributes: [.font: font, .paragraphStyle: style]))
        #expect(ParagraphFormatting.assess(view.accessibilityAttributedString(for: range)) == .loss)

        let italic = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [.font: italic]))
        #expect(ParagraphFormatting.assess(view.accessibilityAttributedString(for: range)) == .loss)
    }

    @Test func listAndAttachmentCharactersFollowExistingTextRules() throws {
        for text in ["• Item", "1. Item", "See \u{FFFC} here"] {
            #expect(ParagraphTransfer.accepts(text, protected: false))
            let written = try #require(DesktopActionExecutor.inserting(text, into: "Before ", selection: NSRange(location: 7, length: 0)))
            #expect(written == "Before " + text)
            #expect(ParagraphWrite.readback(editor: 1, focused: 1, expected: written, text: written)
                    == .verified("AX selection replacement matched"))
            #expect(ParagraphWrite.readback(editor: 1, focused: 1, expected: written, text: "Before ") == .none)
        }
        #expect(ParagraphFormatting.assess(NSAttributedString(string: "• Item")) == .plain)
        #expect(ParagraphFormatting.assess(NSAttributedString(string: "See \u{FFFC} here")) == .loss)
        #expect(!ParagraphTransfer.accepts("•\tItem", protected: false))
    }
}
