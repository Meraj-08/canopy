import AppKit
import CryptoKit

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
                if style == .italic {
                    guard let attributes = font.fontDescriptor.object(forKey: .traits) as? [NSFontDescriptor.TraitKey: Any],
                          let weight = attributes[.weight] as? NSNumber, weight.doubleValue.isFinite else { return nil }
                    info["weight"] = weight
                }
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

    init?(_ before: NSAttributedString, _ range: NSRange, _ find: String, _ replacement: String) {
        guard range.length > 0, let r = Range(range, in: before.string), !find.isEmpty,
              !find.utf8.elementsEqual(replacement.utf8) else { return nil }
        // AXSelectedText writes a single style. Never flatten mixed formatting.
        var run = NSRange()
        let attrs = before.attributes(at: range.location, longestEffectiveRange: &run, in: range)
        guard run == range, let font = attrs[.init("AXFont")] as? [String: Any],
              let name = font["AXFontName"] as? String, !name.isEmpty,
              let size = font["AXFontSize"] as? NSNumber, size.doubleValue > 0 else { return nil }
        let selected = String(before.string[r])
        let source = selected as NSString
        var start = 0
        var output = ""
        while start < source.length {
            let match = source.range(of: find, options: .literal,
                                     range: NSRange(location: start, length: source.length - start))
            if match.location == NSNotFound { break }
            guard source.rangeOfComposedCharacterSequences(for: match) == match else { return nil }
            output += source.substring(with: NSRange(location: start, length: match.location - start)) + replacement
            guard output.utf8.count <= 8192 else { return nil }
            start = NSMaxRange(match)
        }
        value = output + source.substring(from: start)
        guard !value.utf8.elementsEqual(selected.utf8), ParagraphTransfer.accepts(value, protected: false),
              !ActionRisk.disguised(value) else { return nil }
        let result = NSMutableAttributedString(attributedString: before)
        result.replaceCharacters(in: range, with: NSAttributedString(string: value, attributes: attrs))
        guard result.string.utf8.count <= TextEditSelection.documentByteLimit else { return nil }
        expected = result
    }

    func matches(_ after: NSAttributedString) -> Bool {
        expected.string.utf8.elementsEqual(after.string.utf8) && expected.isEqual(to: after)
    }
}
