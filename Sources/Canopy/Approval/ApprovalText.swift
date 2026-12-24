import Foundation

/// Names and text on a card come from other apps, so nothing in them may hide,
/// reorder or push away another part of the question.
enum ApprovalText {
    static let hidden = "[hidden character]"
    static let nameLimit = 48

    /// Every character of a text, with line breaks kept. Characters that can't
    /// be seen are named instead of dropped, because they would be typed too.
    static func exact(_ text: String) -> String {
        let scalars = Array(text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars)
        var out = String.UnicodeScalarView()
        for (index, scalar) in scalars.enumerated() {
            let last = index > 0 ? scalars[index - 1] : nil
            let next = index + 1 < scalars.count ? scalars[index + 1] : nil
            switch scalar.value {
            case 0x0A, 0x09: out.append(scalar)
            case 0x0D, 0x85, 0x2028, 0x2029: out.append("\n")
            case 0xFE0F where styles(last, next), 0x200C where joins(last, next, emoji: false),
                 0x200D where joins(last, next, emoji: true): out.append(scalar)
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
        func differ(_ part: (String) -> [Unicode.Scalar]) -> Bool { part(one) != part(other) }
        var ways: [String] = []
        if differ({ spaces($0) }) { ways.append("spaces or line breaks") }
        if differ({ $0.unicodeScalars.filter(isUnseen) }) { ways.append("hidden characters") }
        if differ({ letters($0.precomposedStringWithCompatibilityMapping) }) { ways.append("letters that look the same") }
        // Only the stored form is left, such as é as one character or two.
        return ways.isEmpty ? "how the same letters are stored" : ways.formatted(.list(type: .and).locale(Locale(identifier: "en_US")))
    }

    /// Each space together with the letter it follows, so a moved one counts too.
    private static func spaces(_ text: String) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = [], last: Unicode.Scalar = "^"
        for scalar in text.precomposedStringWithCanonicalMapping.unicodeScalars where !isUnseen(scalar) {
            if scalar.properties.isWhitespace { out += [twins[last] ?? last, scalar] }
            last = scalar
        }
        return out
    }

    private static func letters(_ text: String) -> [Unicode.Scalar] {
        text.unicodeScalars.filter { !$0.properties.isWhitespace && !isUnseen($0) }
    }

    private static func plain(_ text: String) -> [Unicode.Scalar] {
        letters(text.precomposedStringWithCompatibilityMapping).map { twins[$0] ?? $0 }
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

    /// Hindi and its relatives use both joiners after a virama. Emoji use one
    /// between two pictures.
    private static func joins(_ last: Unicode.Scalar?, _ next: Unicode.Scalar?, emoji: Bool) -> Bool {
        guard let last, let next else { return false }
        if last.properties.canonicalCombiningClass == .virama { return next.properties.isAlphabetic }
        guard emoji, !next.isASCII, next.properties.isEmoji else { return false }
        return last.value == 0xFE0F || (!last.isASCII && last.properties.isEmoji)
    }

    private static func isRightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
        default: false
        }
    }
}
