import ApplicationServices
import CryptoKit
import Foundation

/// A local commitment to exact text and, for selection shortcuts, the selected range.
struct EditorEffect {
    private let digest: SHA256.Digest
    private let documentDigest: SHA256.Digest
    private let selection: NSRange?

    init(_ value: String, selection: NSRange? = nil, document: String = "") {
        documentDigest = SHA256.hash(data: Data(document.utf8))
        digest = SHA256.hash(data: Data(value.utf8))
        self.selection = selection
    }

    func matches(_ value: String, selection current: NSRange?, document: String? = "") -> Bool {
        guard let document else { return false }
        return documentDigest == SHA256.hash(data: Data(document.utf8)) &&
        (selection == nil || current == selection) && digest == SHA256.hash(data: Data(value.utf8))
    }

    static func operation(length: Int, selection: NSRange) -> String {
        if selection.length > 0 { return "replace_selection" }
        return selection.location == length ? "append" : "insert"
    }

    static func allows(_ requested: String?, operation: String) -> Bool {
        switch requested {
        case nil, "new_document": true
        case "insert": operation == "insert" || operation == "append"
        case "append", "replace_selection": operation == requested
        default: false
        }
    }
}

enum EditorTarget {
    // Empty means AX confirmed there is no document path. nil means unknown.
    static func document(status: AXError, path: String?) -> String? {
        if status == .noValue && path == nil { return "" }
        return status == .success ? path : nil
    }

    // Match Python str.strip().casefold() for the three ASCII aliases.
    // Foundation's whitespace set also trims U+200B, which Python preserves.
    private static let searchWhitespace = CharacterSet.whitespacesAndNewlines
        .subtracting(CharacterSet(charactersIn: "\u{200b}"))
        .union(CharacterSet(charactersIn: "\u{1c}\u{1d}\u{1e}\u{1f}"))

    static func search(_ label: String) -> Bool {
        let folded = label.trimmingCharacters(in: searchWhitespace)
            .folding(options: .caseInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        return ["search", "search field", "search box"].contains(folded)
    }

    static func uniqueSearch(ref: Int, elements: [AXElementSnapshot], complete: Bool) -> Bool {
        complete && elements.filter {
            $0.enabled && !$0.secure && ["AXTextArea", "AXTextField", "AXComboBox"].contains($0.role)
                && search($0.label)
        }.map(\.ref) == [ref]
    }
}

enum GoalDocument: Equatable {
    case known(SHA256.Digest)
    case openPanel
    case unknown

    init(status: AXError, path: String?, openPanel: @autoclosure () -> Bool) {
        if let path = EditorTarget.document(status: status, path: path) {
            self = .known(SHA256.hash(data: Data(path.utf8)))
        } else if status == .attributeUnsupported, path == nil, openPanel() {
            self = .openPanel
        } else {
            self = .unknown
        }
    }
}

enum GoalTarget {
    static func acceptsWindow(kind: String, sameProcess: Bool, sameWindow: Bool,
                              expected: GoalDocument, current: @autoclosure () -> GoalDocument) -> Bool {
        guard sameProcess, sameWindow else { return false }
        // These operations target a window or its controls. Explicit file
        // constraints and previously recorded editor effects are checked separately.
        switch kind {
        case "move_window", "maximize", "minimize", "scoped_window", "scroll",
             "drag", "select", "menu", "ax_press", "click":
            return true
        default:
            break
        }
        if expected == .openPanel {
            return kind == "new_document" && current() == .openPanel
        }
        guard case .known = expected else { return false }
        return expected == current()
    }
}

struct SearchScan {
    static let budget: TimeInterval = 0.45
    var complete = true

    mutating func labelPart(status: AXError, value: String?) -> String {
        if status == .success, let value { return value }
        if status != .noValue || value != nil { complete = false }
        return ""
    }

    mutating func parts(title: (AXError, String?), description: (AXError, String?)) -> (String, String) {
        // An explicitly unsupported optional attribute is tolerable only
        // when the other one is known and provides a usable label.
        func optionalAbsent(_ part: (AXError, String?), other: (AXError, String?)) -> Bool {
            part.0 == .attributeUnsupported && part.1 == nil && other.0 == .success &&
                other.1?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        let first = optionalAbsent(title, other: description) ? "" : labelPart(status: title.0, value: title.1)
        let second = optionalAbsent(description, other: title) ? "" : labelPart(status: description.0, value: description.1)
        return (first, second)
    }

    func finished(visited: Int, queued: Int, elapsed: TimeInterval) -> Bool {
        complete && visited == queued && elapsed < Self.budget
    }
}

/// A refresh may invalidate the current target. Only an authorized transition
/// can bind it again, even if the same handle or range reappears later.
struct ImplicitEditor<Field: Equatable> {
    private(set) var field: Field?
    private(set) var selection: NSRange?

    // Bound to the entire exact value so an equal-length replacement, or
    // changed text around the same caret, cannot silently retarget a write.
    private var digest: SHA256.Digest?

    mutating func bind(_ field: Field?, selection: NSRange?, value: String?) {
        guard let field, let value else { self = Self(); return }
        self.field = field
        self.selection = selection
        digest = SHA256.hash(data: Data(value.utf8))
    }

    func matches(_ current: Field?, selection: NSRange?, value: String?) -> Bool {
        guard field != nil, current == field, self.selection == selection, let value else { return false }
        return digest == SHA256.hash(data: Data(value.utf8))
    }

    mutating func observe(_ current: Field?, selection: NSRange?, value: String?) {
        if !matches(current, selection: selection, value: value) { self = Self() }
    }
}
