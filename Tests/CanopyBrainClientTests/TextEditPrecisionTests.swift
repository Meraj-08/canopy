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

    @Test func delimitersInBothArgumentsAndApostrophes() {
        for (request, find, value) in [
            (#"replace "Tea with milk in the selection" with "O'Brien's with tea" in the selection"#,
             "Tea with milk in the selection", "O'Brien's with tea"),
            (#"चयन में "चाय को दूध" को "चाय से बदलो" से बदलो"#, "चाय को दूध", "चाय से बदलो"),
            (#"selection mein "Tea ko coffee" ko "chai se badlo" se badlo"#, "Tea ko coffee", "chai se badlo"),
            ("replace O'Brien with D'Souza in selection", "O'Brien", "D'Souza")
        ] {
            #expect(CommandIntentParser.everyday(request) == .replaceSelection(find, value))
        }
        for request in [#"replace "Tea with milk in selection"#, #"replace "Tea"" with milk in selection"#,
                        #"replace Tea with "milk" "extra" in selection"#, #"replace "Tea" with "milk in selection"#] {
            #expect(CommandIntentParser.everyday(request) == nil)
        }
    }

    private func replacement(_ text: NSAttributedString, _ range: NSRange,
                             _ find: String, _ new: String) -> TextEditReplacement? {
        try? TextEditReplacement(text, range, find, new)
    }

    @Test func approvalCountsOnlyWholeMatches() throws {
        let text = "Tea Team Tea"
        let span = NSRange(location: 0, length: text.utf16.count)
        let before = sample(span: span, text: text)
        let edit = try TextEditReplacement(before, span, "Tea", "Coffee")
        #expect(edit.title == "Replace 2 matches in the selection?")
        do {
            _ = try TextEditReplacement(before, NSRange(location: 4, length: 4), "Tea", "Coffee")
            Issue.record("Partial match accepted")
        } catch let failure as EverydayFailure {
            #expect(failure.message == "No whole word matched in the selection.")
        }
        let tooLong = String(repeating: "a", count: 1024)
        #expect(replacement(before, span, "Tea", tooLong) == nil)
    }

    @Test func preservedFontAxes() throws {
        let bold = try #require(ParagraphBoldProof(before: sample("HelveticaNeue"), range: range))
        #expect(bold.matches(sample("HelveticaNeue-Bold")))
        #expect(!bold.matches(sample("HelveticaNeue-CondensedBold")))
        #expect(!bold.matches(sample("HelveticaNeue-BoldItalic")))
        let italic = try #require(ParagraphBoldProof(before: sample("HelveticaNeue"), range: range, style: .italic))
        #expect(italic.matches(sample("HelveticaNeue-Italic")))
        #expect(!italic.matches(sample("HelveticaNeue-CondensedBold")))
    }

    @Test func wholeWordsRespectDocumentEdges() {
        func edit(_ text: String, _ find: String, _ selection: NSRange? = nil) -> String? {
            let span = selection ?? NSRange(location: 0, length: text.utf16.count)
            return replacement(sample(span: span, text: text), span, find, "X")?.value
        }
        #expect(edit("Team Tea Tea2 Tea", "Tea") == "Team X Tea2 X")
        #expect(edit("Team", "Tea", NSRange(location: 0, length: 3)) == nil)
        #expect(edit("aTea", "Tea", NSRange(location: 1, length: 3)) == nil)
        #expect(edit("चायवाला चाय कचाय", "चाय") == "चायवाला X कचाय")
        #expect(edit("कीमत की", "की") == "कीमत X")
        #expect(edit("e\u{301}Tea Tea", "Tea") == "e\u{301}Tea X")
        #expect(edit("Tea!two aTea!", "Tea!") == "Xtwo aTea!")
        #expect(edit("a#Tea #Team", "#Tea") == "aX #Team")
        #expect(edit("12 123 512", "12") == "X 123 512")
    }

    @Test func predictedDocumentMustFitReadback() {
        let before = sample(text: "X\nTea" + String(repeating: ".", count: 262144 - 5))
        let fits = replacement(before, range, "Tea", "च") != nil
        let tooLarge = replacement(before, range, "Tea", "Coffee") != nil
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
        let edit = try #require(replacement(value, selection, "Tea", "चाय"))
        #expect(edit.value == "चाय चाय")
        #expect(edit.matches(sample(text: "Tea चाय चाय Tea")))
        #expect(!edit.matches(sample(text: "चाय चाय चाय Tea")))
        #expect(replacement(value, selection, "tea", "coffee") == nil)
        #expect(replacement(value, selection, "Tea", "Tea") == nil)
        value.addAttribute(.init("AXUnderline"), value: 1, range: .init(location: 4, length: 2))
        #expect(replacement(value, selection, "Tea", "coffee") == nil)
    }

    @Test func lastReadRequiresOneFocusedExactSelection() {
        let approved = TextEditSelection(range: range, text: "Tea", replacementField: nil)
        #expect(approved.matches(focused: true, ranges: [range], selected: "Tea"))
        #expect(!approved.matches(focused: false, ranges: [range], selected: "Tea"))
        #expect(!approved.matches(focused: nil, ranges: [range], selected: "Tea"))
        #expect(!approved.matches(focused: true, ranges: [range, range], selected: "Tea"))
        #expect(!approved.matches(focused: true, ranges: [], selected: "Tea"))
        #expect(!approved.matches(focused: true, ranges: nil, selected: "Tea"))
        #expect(!approved.matches(focused: true, ranges: [range], selected: nil))
        #expect(!approved.matches(focused: true, ranges: [range], selected: ""))
        #expect(!approved.matches(focused: true, ranges: [range], selected: "tea"))
        let accent = TextEditSelection(range: range, text: "Café", replacementField: nil)
        #expect(!accent.matches(focused: true, ranges: [range], selected: "Cafe\u{301}"))
    }

    @Test func replacementRechecksWholeFieldAfterHold() {
        let original = "X\nTea\nCafé"
        let approved = TextEditSelection(range: range, text: "Tea", replacementField: original)
        for observed: String? in [original, nil, "XaTea\nCafé", "X\nTea\nCafe\u{301}", "X\nTea\nOther"] {
            var field: String? = original
            let refusal = TextEditSelection.precommit(approved, hold: {
                field = observed
                return nil
            }, read: {
                $0.matches(focused: true, ranges: [range], selected: "Tea", field: field)
            })
            if observed?.utf8.elementsEqual(original.utf8) == true {
                #expect(refusal == nil)
            } else {
                #expect(refusal?.isCleanUnsentResult == true)
            }
        }
    }

    @Test func coverThenOneLiveRead() {
        let selection = TextEditSelection(range: range, text: "Tea", replacementField: nil)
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
        #expect(replacement(before, selected, "e", "o") == nil)
        #expect(replacement(before, selected, "Café", "Tea") == nil)
        #expect(replacement(before, selected, "Cafe\u{301}", "Tea")?.value == "Tea")
    }
}
