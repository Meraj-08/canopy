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
        let key = NSAttributedString.Key("AXFont")
        let underline = NSAttributedString.Key("AXUnderline")
        let result = NSMutableAttributedString(string: String(repeating: " ", count: text.length))
        var size: Double?
        var index = 0
        while index < text.length {
            var run = NSRange()
            var attrs = text.attributes(at: index, effectiveRange: &run)
            guard var info = attrs[key] as? [String: Any], let name = info["AXFontName"] as? String,
                  let font = NSFont(name: name, size: 12), font.fontName == name,
                  NSMaxRange(run) > index else { return nil }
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
