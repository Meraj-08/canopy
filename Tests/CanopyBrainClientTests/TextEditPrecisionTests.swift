import Foundation
import Testing
@testable import CanopyBrainClient

@MainActor
struct TextEditPrecisionTests {
    @Test func spokenAndTyped() throws {
        for (operation, requests) in [
            ("heading_size", ["Increase heading size", "शीर्षक बड़ा करो", "heading badi karo", "heading ka size badhao"]),
            ("italic", ["Make selection italic", "इटैलिक करो", "italic karo", "TextEdit mein ise italic karo", "इसे इटैलिक करो"]),
            ("underline", ["Underline selection", "रेखांकित करो", "underline karo", "In TextEdit, underline this"]),
            ("replace_selection", ["Replace Tea with चाय in the selection", "चयन में Tea को चाय से बदलो",
                                   "selection mein Tea ko चाय se badlo"])
        ] {
            var fields = ["operation": operation]
            if operation == "replace_selection" { fields["item"] = "Tea"; fields["payload"] = "चाय" }
            let args = try JSONDecoder().decode(DesktopAction.Arguments.self, from: JSONEncoder().encode(fields))
            for request in requests {
                #expect(EverydayIntent.checked(signed: args, local: request) != nil)
                #expect(EverydayIntent.checked(signed: args, local: "in Notes, " + request) == nil)
            }
            #expect(EverydayIntent.checked(signed: args, local: "replace tea with चाय in selection") == nil)
        }
    }

    private let range = NSRange(location: 2, length: 3)
    private func sample(_ name: String = "Helvetica", size: Double = 12, underline: Bool = false,
                        span: NSRange? = nil, text: String = "X\nTea\nY") -> NSMutableAttributedString {
        let key = NSAttributedString.Key("AXFont")
        let value = NSMutableAttributedString(string: text, attributes: [key: ["AXFontName": "Helvetica", "AXFontSize": 12]])
        value.addAttribute(key, value: ["AXFontName": name, "AXFontSize": size], range: span ?? range)
        if underline { value.addAttribute(.init("AXUnderline"), value: 1, range: span ?? range) }
        return value
    }

    @Test func quotedReplacementSeparators() throws {
        for (request, value) in [
            (#"replace "Tea" with "Coffee with milk" in the selection"#, "Coffee with milk"),
            (#"चयन में "Tea" को "दूध को गर्म करो" से बदलो"#, "दूध को गर्म करो"),
            (#"selection mein Tea ko "doodh ko garam karo" se badlo"#, "doodh ko garam karo")
        ] {
            let fields = ["operation": "replace_selection", "item": "Tea", "payload": value]
            let args = try JSONDecoder().decode(DesktopAction.Arguments.self, from: JSONEncoder().encode(fields))
            #expect(EverydayIntent.checked(signed: args, local: request) == .replaceSelection("Tea", value))
            #expect(EverydayIntent.checked(signed: args, local: request.replacingOccurrences(of: "Tea", with: "tea")) == nil)
        }
    }

    @Test func predictedDocumentMustFitReadback() {
        let before = sample(text: "X\nTea" + String(repeating: "a", count: 262144 - 5))
        let fits = TextEditReplacement(before, range, "Tea", "च") != nil
        let tooLarge = TextEditReplacement(before, range, "Tea", "Coffee") != nil
        #expect(fits)
        #expect(!tooLarge)
    }

    @Test func italicPreservesWeight() throws {
        let proof = try #require(ParagraphBoldProof(before: sample("HelveticaNeue-Light"), range: range, style: .italic))
        #expect(proof.matches(sample("HelveticaNeue-LightItalic")))
        #expect(!proof.matches(sample("HelveticaNeue-Italic")))
    }

    @Test func exactStyleOnly() throws {
        for style: TextEditStyle in [.italic, .underline, .headingSize] {
            func changed(_ span: NSRange) -> NSMutableAttributedString {
                sample(style == .italic ? "Helvetica-Oblique" : "Helvetica", size: style == .headingSize ? 13 : 12,
                       underline: style == .underline, span: span)
            }
            let proof = try #require(ParagraphBoldProof(before: sample(), range: range, style: style))
            #expect(proof.matches(changed(range)))
            #expect(!proof.matches(sample()))
            #expect(!proof.matches(changed(NSRange(location: 2, length: 2))))
            #expect(!proof.matches(changed(NSRange(location: 1, length: 4))))
            let extra = changed(range)
            extra.addAttribute(.init("AXUnderline"), value: 1, range: NSRange(location: 0, length: 1))
            #expect(!proof.matches(extra))
            let edited = changed(range)
            edited.replaceCharacters(in: NSRange(location: 0, length: 1), with: "Z")
            #expect(!proof.matches(edited))
            if style != .headingSize {
                #expect(ParagraphBoldProof(before: changed(range), range: range, style: style) == nil)
            }
        }
        #expect(ParagraphBoldProof(before: sample(), range: .init(location: 2, length: 2), style: .headingSize) == nil)
        #expect(ParagraphBoldProof(before: NSAttributedString(string: "X\nTea"), range: range, style: .italic) == nil)
        #expect(throws: EverydayFailure.self) { try TextEditStyle.italic.requireRich(false) }
    }

    @Test func exactSelectionReplacement() throws {
        let text = "Tea Tea Tea Tea"
        let selection = NSRange(location: 4, length: 7)
        let value = sample(text: text)
        let edit = try #require(TextEditReplacement(value, selection, "Tea", "चाय"))
        #expect(edit.value == "चाय चाय")
        #expect(edit.matches(sample(text: "Tea चाय चाय Tea")))
        #expect(!edit.matches(sample(text: "चाय चाय चाय Tea")))
        #expect(TextEditReplacement(value, selection, "tea", "coffee") == nil)
        #expect(TextEditReplacement(value, selection, "Tea", "Tea") == nil)
        value.addAttribute(.init("AXUnderline"), value: 1, range: .init(location: 4, length: 2))
        #expect(TextEditReplacement(value, selection, "Tea", "coffee") == nil)
    }

    @Test func lastReadRequiresOneFocusedExactSelection() {
        let approved = TextEditSelection(range: range, text: "Tea")
        #expect(approved.matches(focused: true, ranges: [range], selected: "Tea"))
        #expect(!approved.matches(focused: false, ranges: [range], selected: "Tea"))
        #expect(!approved.matches(focused: nil, ranges: [range], selected: "Tea"))
        #expect(!approved.matches(focused: true, ranges: [range, range], selected: "Tea"))
        #expect(!approved.matches(focused: true, ranges: [], selected: "Tea"))
        #expect(!approved.matches(focused: true, ranges: nil, selected: "Tea"))
        #expect(!approved.matches(focused: true, ranges: [range], selected: nil))
        #expect(!approved.matches(focused: true, ranges: [range], selected: ""))
        #expect(!approved.matches(focused: true, ranges: [range], selected: "tea"))
        let accent = TextEditSelection(range: range, text: "Café")
        #expect(!accent.matches(focused: true, ranges: [range], selected: "Cafe\u{301}"))
    }

    @Test func coverThenOneLiveRead() {
        let selection = TextEditSelection(range: range, text: "Tea")
        for covered in [true, false] {
            var events: [String] = []
            var text = "Tea"
            let refusal = TextEditSelection.precommit(selection, hold: {
                events.append("hold")
                text = "New"
                return covered ? .refused("Covered") : nil
            }, read: {
                events.append("read")
                return $0.matches(focused: true, ranges: [range], selected: text)
            })
            #expect(refusal != nil)
            #expect(events == (covered ? ["hold"] : ["hold", "read"]))
        }
    }

    @Test func noPartialGraphemesOrCanonicalSubstitution() {
        let text = "X\nCafe\u{301}\nY"
        let before = sample(span: .init(location: 2, length: 5), text: text)
        let selected = NSRange(location: 2, length: 5)
        #expect(TextEditReplacement(before, selected, "e", "o") == nil)
        #expect(TextEditReplacement(before, selected, "Café", "Tea") == nil)
        #expect(TextEditReplacement(before, selected, "Cafe\u{301}", "Tea")?.value == "Tea")
    }
}
