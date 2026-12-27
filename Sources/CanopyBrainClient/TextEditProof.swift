import AppKit
import CryptoKit
import CoreText

enum TextEditStyle: Equatable {
    case bold, italic, underline, headingSize

    var command: String {
        switch self {
        case .bold: "Bold"
        case .italic: "Italic"
        case .underline: "Underline"
        case .headingSize: "Bigger"
        }
    }

    func requireRich(_ rich: Bool) throws {
        if !rich { throw EverydayFailure("Plain text can’t hold formatting.") }
    }
}

private struct AXTextRun {
    static let fontKey = NSAttributedString.Key("AXFont")
    static let underlineKey = NSAttributedString.Key("AXUnderline")

    let attributes: [NSAttributedString.Key: Any]
    let range: NSRange

    init?(_ text: NSAttributedString, at index: Int) {
        var range = NSRange()
        attributes = text.attributes(at: index, effectiveRange: &range)
        guard NSMaxRange(range) > index else { return nil }
        self.range = range
    }

    var fontInfo: [String: Any]? { attributes[Self.fontKey] as? [String: Any] }

    var axFont: NSFont? {
        guard let name = fontInfo?["AXFontName"] as? String,
              let font = NSFont(name: name, size: 12), font.fontName == name else { return nil }
        return font
    }
}

package enum ParagraphFormatting: Equatable, Sendable {
    case plain, loss, unreadable

    @MainActor static func assess(_ text: NSAttributedString?) -> Self {
        guard let text else { return .unreadable }
        let structural: [NSAttributedString.Key] = [
            .init("AXLink"), .link, .init("AXAttachment"), .attachment,
            .init("AXListItemLevel"), .init("AXListItemPrefix"), .init("AXListItemIndex")
        ]
        let flags: [NSAttributedString.Key] = [
            AXTextRun.underlineKey, .underlineStyle, .init("AXFontBold"), .init("AXFontItalic"),
            .init("AXStrikethrough"), .strikethroughStyle, .init("AXSuperscript"), .init("AXShadow")
        ]
        let colourKeys: Set<NSAttributedString.Key> = [
            .init("AXForegroundColor"), .init("AXBackgroundColor"), .foregroundColor, .backgroundColor
        ]
        var previousColours: NSDictionary?
        var previousFontName: String?
        var previousSize: Double?
        var unreadable = false
        var index = 0
        while index < text.length {
            guard let run = AXTextRun(text, at: index) else { return .unreadable }
            index = NSMaxRange(run.range)
            let attrs = run.attributes
            if structural.contains(where: { attrs[$0] != nil }) { return .loss }
            for key in flags {
                guard let value = attrs[key] else { continue }
                if let number = value as? NSNumber {
                    if number.doubleValue != 0 { return .loss }
                } else {
                    unreadable = true
                }
            }
            for key: NSAttributedString.Key in [.init("AXParagraphStyle"), .paragraphStyle] {
                guard let value = attrs[key] else { continue }
                if let style = value as? NSParagraphStyle {
                    if !style.textLists.isEmpty { return .loss }
                } else {
                    unreadable = true
                }
            }
            let colours = NSDictionary(dictionary: attrs.filter { colourKeys.contains($0.key) })
            if let previousColours, !previousColours.isEqual(colours) { return .loss }
            previousColours = colours

            guard attrs[AXTextRun.fontKey] != nil || attrs[.font] != nil else { continue }
            let font = run.axFont ?? attrs[.font] as? NSFont
            let fontInfo = run.fontInfo
            if fontInfo?["AXFontBold"] as? Bool == true || fontInfo?["AXFontItalic"] as? Bool == true { return .loss }
            if let name = fontInfo?["AXFontName"] as? String ?? font?.fontName {
                if let previousFontName, previousFontName != name { return .loss }
                previousFontName = name
            }
            if let font {
                let traits = font.fontDescriptor.symbolicTraits
                if traits.contains(.bold) || traits.contains(.italic) { return .loss }
            } else {
                // AppKit can report a private system face that NSFont cannot open by name.
                let italic = NSFontManager.shared.convert(.systemFont(ofSize: 12), toHaveTrait: .italicFontMask)
                if italic.fontDescriptor.symbolicTraits.contains(.italic),
                   fontInfo?["AXFontName"] as? String == italic.fontName { return .loss }
                unreadable = true
            }
            let size = fontInfo?["AXFontSize"] as? NSNumber
            let points = size?.doubleValue ?? (fontInfo == nil ? font.map { Double($0.pointSize) } : nil)
            if let points, points.isFinite, points > 0 {
                if let previousSize, previousSize != points { return .loss }
                previousSize = points
            } else {
                unreadable = true
            }
        }
        if text.string.unicodeScalars.contains("\u{FFFC}") { return .loss }
        return unreadable ? .unreadable : .plain
    }
}

/// Compare the complete runs with just the requested trait removed inside the
/// selection. Keep only attributes, offsets and a digest of the document.
@MainActor
struct ParagraphBoldProof {
    private let digest: SHA256.Digest
    private let range: NSRange
    private let style: TextEditStyle
    private let baseline: NSAttributedString
    let size: Double?

    init?(before: NSAttributedString, range: NSRange, style: TextEditStyle = .bold) {
        guard range.length > 0, Range(range, in: before.string) != nil else { return nil }
        if style == .headingSize {
            var start = 0, end = 0
            (before.string as NSString).getParagraphStart(&start, end: nil, contentsEnd: &end,
                for: NSRange(location: range.location, length: 0))
            guard range.location == start, NSMaxRange(range) == end else { return nil }
        }
        guard let runs = Self.runs(before, range, style, applied: false) else { return nil }
        baseline = runs.attributes
        size = runs.size
        self.range = range
        self.style = style
        digest = SHA256.hash(data: Data(before.string.utf8))
    }

    private static func runs(_ text: NSAttributedString, _ range: NSRange, _ style: TextEditStyle,
                             applied: Bool) -> (attributes: NSAttributedString, size: Double?)? {
        let key = AXTextRun.fontKey
        let underline = AXTextRun.underlineKey
        let result = NSMutableAttributedString(string: String(repeating: " ", count: text.length))
        var size: Double?
        var index = 0
        while index < text.length {
            guard let entry = AXTextRun(text, at: index), var info = entry.fontInfo,
                  let font = entry.axFont else { return nil }
            var attrs = entry.attributes
            let run = entry.range
            if style != .bold {
                guard let points = info["AXFontSize"] as? NSNumber, points.doubleValue.isFinite,
                      points.doubleValue > 0 else { return nil }
            }
            result.setAttributes(attrs, range: run)
            index = NSMaxRange(run)
            let selected = NSIntersectionRange(range, run)
            guard selected.length > 0 else { continue }
            switch style {
            case .italic, .bold:
                let trait: NSFontDescriptor.SymbolicTraits = style == .italic ? .italic : .bold
                let traits = font.fontDescriptor.symbolicTraits
                guard traits.contains(trait) == applied, let family = font.familyName else { return nil }
                // A regular and a light face may have identical symbolic traits.
                // Only the requested axis may change between the two reads.
                let axes = CTFontCopyTraits(font as CTFont) as NSDictionary
                let preserved = style == .italic ? kCTFontWeightTrait : kCTFontSlantTrait
                guard let width = axes[kCTFontWidthTrait] as? NSNumber, width.doubleValue.isFinite,
                      let other = axes[preserved] as? NSNumber, other.doubleValue.isFinite else { return nil }
                info["width"] = width
                info[preserved as String] = other
                info.removeValue(forKey: "AXFontName")
                info.removeValue(forKey: "AXVisibleName")
                info["family"] = family
                info["traits"] = traits.subtracting(trait).rawValue
            case .underline:
                if let raw = attrs.removeValue(forKey: underline) {
                    guard let value = raw as? NSNumber, (value.intValue != 0) == applied else { return nil }
                } else if applied { return nil }
            case .headingSize:
                guard let points = info.removeValue(forKey: "AXFontSize") as? NSNumber,
                      size == nil || size == points.doubleValue else { return nil }
                size = points.doubleValue
            }
            attrs[key] = info
            result.setAttributes(attrs, range: selected)
        }
        return (result, size)
    }

    func matches(_ after: NSAttributedString) -> Bool {
        guard SHA256.hash(data: Data(after.string.utf8)) == digest,
              let runs = Self.runs(after, range, style, applied: true),
              baseline.isEqual(to: runs.attributes) else { return false }
        if let size { return (runs.size ?? 0) > size }
        return true
    }

    func readback<Editor: Equatable>(editor: Editor, focused: Editor?, selected: NSRange?,
                                    after: NSAttributedString?, mark: String?) -> GeneralAction.Effect {
        guard mark?.isEmpty == false, editor == focused, selected == range, let after,
              matches(after) else { return .none }
        return .verified("AX bold range matched without changing text")
    }
}

struct TextEditReplacement {
    let value: String
    private let expected: NSAttributedString

    let title: String

    init(_ before: NSAttributedString, _ range: NSRange, _ find: String, _ replacement: String) throws {
        let invalid = EverydayFailure("Check the exact words and select text with one style.")
        guard range.length > 0, range.length <= TextEditSelection.rangeLimit,
              let r = Range(range, in: before.string), let first = find.first, let last = find.last,
              !find.utf8.elementsEqual(replacement.utf8) else { throw invalid }
        let selected = String(before.string[r])
        guard ParagraphTransfer.accepts(selected, protected: false) else { throw invalid }

        // Transparent bounds let the lookarounds see adjacent document text,
        // even when the user selected just the first part of a word.
        let word = #"[\p{L}\p{N}\p{M}\p{Pc}]"#
        let left = first.isLetter || first.isNumber ? "(?<!\(word))" : ""
        let right = last.isLetter || last.isNumber ? "(?!\(word))" : ""
        let pattern = left + NSRegularExpression.escapedPattern(for: find) + right
        let regex = try NSRegularExpression(pattern: pattern)
        let source = before.string as NSString
        let matches = regex.matches(in: before.string, options: .withTransparentBounds, range: range)
            .map(\.range).filter { source.rangeOfComposedCharacterSequences(for: $0) == $0 }
        guard !matches.isEmpty else { throw EverydayFailure("No whole word matched in the selection.") }

        // AXSelectedText writes a single style. Never flatten mixed formatting.
        var run = NSRange()
        let attrs = before.attributes(at: range.location, longestEffectiveRange: &run, in: range)
        guard run == range, let font = attrs[.init("AXFont")] as? [String: Any],
              let name = font["AXFontName"] as? String, !name.isEmpty,
              let size = font["AXFontSize"] as? NSNumber, size.doubleValue > 0 else { throw invalid }
        let tooLong = EverydayFailure("The replacement is too long to verify.")
        var start = range.location
        var output = ""
        for match in matches {
            output += source.substring(with: NSRange(location: start, length: match.location - start)) + replacement
            guard output.utf16.count <= TextEditSelection.rangeLimit else { throw tooLong }
            start = NSMaxRange(match)
        }
        value = output + source.substring(with: NSRange(location: start, length: NSMaxRange(range) - start))
        guard value.utf16.count <= TextEditSelection.rangeLimit,
              ParagraphTransfer.accepts(value, protected: false), !ActionRisk.disguised(value),
              !value.utf8.elementsEqual(selected.utf8) else { throw invalid }
        title = matches.count == 1 ? "Replace 1 match in the selection?" :
            "Replace \(matches.count) matches in the selection?"
        let result = NSMutableAttributedString(attributedString: before)
        result.replaceCharacters(in: range, with: NSAttributedString(string: value, attributes: attrs))
        guard result.string.utf8.count <= TextEditSelection.documentByteLimit else { throw tooLong }
        expected = result
    }

    func matches(_ after: NSAttributedString) -> Bool {
        expected.string.utf8.elementsEqual(after.string.utf8) && expected.isEqual(to: after)
    }
}
