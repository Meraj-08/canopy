import Foundation

/// Names and text on a card come from other apps, so nothing in them may hide,
/// reorder or push away another part of the question.
enum ApprovalText {
    static let hidden = "[hidden character]"
    static let nameLimit = 48

    /// Every character of a text, with line breaks kept. Characters that can't
    /// be seen are named instead of dropped, because they would be typed too.
    static func exact(_ text: String) -> String {
        var out = String.UnicodeScalarView()
        var last: Unicode.Scalar?
        for scalar in text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars {
            switch scalar.value {
            case 0x0A, 0x09: out.append(scalar)
            case 0x0D, 0x85, 0x2028, 0x2029: out.append("\n")
            case 0xFE00...0xFE0F: out.append(scalar)
            // Hindi and joined emoji need these, one at a time and after something.
            case 0x200C, 0x200D:
                if let last, !last.properties.isWhitespace, !isInvisible(last) {
                    out.append(scalar)
                } else {
                    out.append(contentsOf: hidden.unicodeScalars)
                }
            default:
                if isInvisible(scalar) { out.append(contentsOf: hidden.unicodeScalars) } else { out.append(scalar) }
            }
            last = scalar
        }
        return String(out)
    }

    /// One line, for names, addresses and people. Nil when there is nothing to read.
    static func line(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = exact(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.isEmpty ? nil : line
    }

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

    private static func isRightToLeft(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0590...0x08FF, 0xFB1D...0xFDFF, 0xFE70...0xFEFC, 0x10800...0x10FFF, 0x1E800...0x1EFFF: true
        default: false
        }
    }
}
