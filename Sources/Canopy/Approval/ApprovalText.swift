import AppKit
import CoreText

/// Names and text on a card come from other apps, so nothing in them may hide,
/// reorder or push away another part of the question.
enum ApprovalText {
    static let hidden = "[hidden character]"
    static let nameLimit = 48

    /// Every character of a text, with line breaks kept. Characters that can't
    /// be seen are named instead of dropped, because they would be typed too.
    static func exact(_ text: String) -> String {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n")
        let scalars = Array(text.unicodeScalars)
        let joined = emojiJoiners(in: text)
        var out = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            let last = index > 0 ? scalars[index - 1] : nil
            let next = index + 1 < scalars.count ? scalars[index + 1] : nil
            switch scalar.value {
            case 0x0A, 0x09: out.append(scalar)
            case 0x0D, 0x85, 0x2028, 0x2029: out.append("\n")
            case 0xFE0F where styles(last, next), 0x200C where joinsConsonants(scalars, at: index),
                 0x200D where joined.contains(index) || joinsConsonants(scalars, at: index): out.append(scalar)
            case 0xFE00...0xFE0F: out.append(contentsOf: hidden.unicodeScalars)
            default:
                if isInvisible(scalar) { out.append(contentsOf: hidden.unicodeScalars) } else { out.append(scalar) }
            }
        }
        return String(out)
    }

    /// One line, for names, addresses and people. Only a single ordinary space
    /// between two visible characters stays a space. Nil when it is empty.
    static func line(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        let scalars = Array(exact(text).unicodeScalars)
        var out = ""
        for (index, scalar) in scalars.enumerated() {
            switch scalar {
            case "\n": out += "[line break]"
            case "\t": out += "[tab]"
            case " ":
                let isInside = index > 0 && index + 1 < scalars.count && !scalars[index - 1].properties.isWhitespace
                out += isInside ? " " : "[space]"
            default:
                if scalar.properties.isWhitespace { out += "[unusual space]" } else { out.unicodeScalars.append(scalar) }
            }
        }
        return out
    }

    /// How two texts differ when a person could not see it. Nil when they are
    /// the same, or when the difference is plain to see.
    static func hiddenDifference(_ one: String, _ other: String) -> String? {
        guard !one.unicodeScalars.elementsEqual(other.unicodeScalars) else { return nil }
        guard line(one) == line(other) || plain(one) == plain(other) else { return nil }
        func differ(_ wanted: (Unicode.Scalar) -> Bool) -> Bool { places(one, wanted) != places(other, wanted) }
        var ways: [String] = []
        if differ(\.properties.isWhitespace) { ways.append("spaces or line breaks") }
        // The last test finds one that only moved to the other side of a space.
        if differ(isUnseen) || (ways.isEmpty && differ { isUnseen($0) || $0.properties.isWhitespace }) {
            ways.append("hidden characters")
        }
        if letters(one) != letters(other) { ways.append("letters that look the same") }
        // Only the stored form is left, such as é as one character or two.
        return ways.isEmpty ? "how the same letters are stored" : ways.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }

    private struct Place: Equatable {
        let scalar: Unicode.Scalar
        /// How many letters come before it, however those letters are stored.
        let after: Int
    }

    /// Where the wanted spaces or hidden characters are, so a moved one counts.
    private static func places(_ text: String, _ wanted: (Unicode.Scalar) -> Bool) -> [Place] {
        var out: [Place] = [], count = 0, run = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            guard scalar.properties.isWhitespace || isUnseen(scalar) else { run.append(scalar); continue }
            count += letters(String(run)).count
            run = .init()
            if wanted(scalar) { out.append(Place(scalar: scalar, after: count)) }
        }
        return out
    }

    /// The visible letters in one fixed form. Taken apart, not composed, so a
    /// hidden character between a letter and its accent changes nothing here.
    private static func letters(_ text: String) -> [Unicode.Scalar] {
        text.decomposedStringWithCompatibilityMapping.unicodeScalars.filter { !$0.properties.isWhitespace && !isUnseen($0) }
    }

    private static func plain(_ text: String) -> [Unicode.Scalar] {
        letters(text).map { twins[$0] ?? $0 }
    }

    /// Hidden characters, and the joiners and styles that `exact` keeps.
    private static func isUnseen(_ scalar: Unicode.Scalar) -> Bool {
        !scalar.properties.isWhitespace && isInvisible(scalar)
    }

    /// Cyrillic and Greek letters, and strokes, that look like a Latin letter.
    private static let twins: [Unicode.Scalar: Unicode.Scalar] = Dictionary(uniqueKeysWithValues: zip(
        "асеорхуіјѕһԁԛԝӏАВЕКМНОРСТХУІЈЅοναΑΒΕΖΗΙΚΜΝΟΡΤΥΧI|1".unicodeScalars,
        "aceopxyijshdqwlABEKMHOPCTXYlJSovaABEZHlKMNOPTYXlll".unicodeScalars))

    static func isLong(_ line: String) -> Bool {
        line.count > nameLimit || line.unicodeScalars.count > nameLimit * 4
    }

    /// Both ends of a long name. The card then also shows all of it further down.
    static func short(_ line: String) -> String {
        guard isLong(line) else { return line }
        let characters = line.prefix(nameLimit - 19) + "…" + line.suffix(18)
        guard characters.unicodeScalars.count > nameLimit * 4 else { return String(characters) }
        // Marks piled onto one letter. Cut inside it, but keep the end.
        let scalars = line.unicodeScalars
        return String(String.UnicodeScalarView(scalars.prefix(nameLimit - 19))) + "…"
            + String(String.UnicodeScalarView(scalars.suffix(18)))
    }

    /// A name inside our own sentence. Right-to-left names are kept from
    /// changing the order of the words around them.
    static func quoted(_ line: String) -> String {
        let name = short(line)
        return "“" + (name.unicodeScalars.contains(where: isRightToLeft) ? "\u{2068}\(name)\u{2069}" : name) + "”"
    }

    private static func isInvisible(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .control, .format, .privateUse, .unassigned, .surrogate: true
        // The empty Braille cell looks like a space and is not one.
        default: scalar.properties.isDefaultIgnorableCodePoint || scalar.value == 0x2800
        }
    }

    /// An emoji drawn in colour, or a digit in a key such as 1️⃣. After
    /// anything else the character changes nothing that can be seen.
    private static func styles(_ last: Unicode.Scalar?, _ next: Unicode.Scalar?) -> Bool {
        guard let last, last.properties.isEmoji else { return false }
        return last.isASCII ? next?.value == 0x20E3 : !last.properties.isEmojiPresentation
    }

    /// Hindi and its relatives use both joiners after a virama, to choose how
    /// two consonants of the same script are joined. Anywhere else they can
    /// change nothing that is seen.
    private static func joinsConsonants(_ scalars: [Unicode.Scalar], at index: Int) -> Bool {
        guard index >= 2, index + 1 < scalars.count,
              let script = consonantScript(scalars[index + 1]),
              scalars[index - 1].value == (script == 0x0D80 ? 0x0DCA : script + 0x4D) else { return false }
        var base = index - 2
        // A dot below, as in ज़, belongs to the consonant before it.
        if script != 0x0D80, scalars[base].value == script + 0x3C { base -= 1 }
        return base >= 0 && consonantScript(scalars[base]) == script
    }

    /// The first code point of the script a consonant belongs to. Tamil and
    /// Gurmukhi are left out: a joiner there nearly always changes nothing.
    private static func consonantScript(_ scalar: Unicode.Scalar) -> UInt32? {
        let script = scalar.value & ~0x7F, offset = scalar.value & 0x7F
        guard scalar.properties.generalCategory == .otherLetter else { return nil }
        switch script {
        case 0x0D80: return (0x1A...0x46).contains(offset) ? script : nil
        case 0x0980 where offset == 0x70 || offset == 0x71: return script
        case 0x0900, 0x0980, 0x0A80, 0x0B00, 0x0C00, 0x0C80, 0x0D00:
            return (0x15...0x39).contains(offset) || (0x58...0x5F).contains(offset) ? script : nil
        default: return nil
        }
    }

    /// Joiners inside emoji that this Mac really draws as one picture. Two
    /// pictures side by side would hide the joiner between them.
    private static func emojiJoiners(in text: String) -> Set<Int> {
        guard text.unicodeScalars.contains("\u{200D}") else { return [] }
        var out: Set<Int> = [], start = 0
        for character in text {
            let scalars = Array(character.unicodeScalars)
            defer { start += scalars.count }
            // The longest real emoji has ten parts.
            guard scalars.count <= 16, scalars.contains("\u{200D}") else { continue }
            let isWhole = scalars.indices.allSatisfy { index in
                let last = index > 0 ? scalars[index - 1] : nil
                let next = index + 1 < scalars.count ? scalars[index + 1] : nil
                switch scalars[index].value {
                case 0x200D: return last != nil && next.map(isPicture) == true
                case 0xFE0F: return styles(last, next)
                default: return isPicture(scalars[index])
                }
            }
            guard isWhole, width(String(character)) < width("😀") * 1.5 else { continue }
            out.formUnion(scalars.indices.filter { scalars[$0].value == 0x200D }.map { start + $0 })
        }
        return out
    }

    private static func isPicture(_ scalar: Unicode.Scalar) -> Bool {
        !scalar.isASCII && scalar.properties.isEmoji
    }

    private static func width(_ text: String) -> Double {
        let font = NSFont.systemFont(ofSize: 13)
        return CTLineGetTypographicBounds(CTLineCreateWithAttributedString(
            NSAttributedString(string: text, attributes: [.font: font])), nil, nil, nil)
    }

    private static func isRightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
        default: false
        }
    }
}
