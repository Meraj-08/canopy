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

    static func search(_ label: String) -> Bool {
        ["search", "search field", "search box"].contains(
            label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    static func uniqueSearch(ref: Int, elements: [AXElementSnapshot], complete: Bool) -> Bool {
        complete && elements.filter {
            $0.enabled && !$0.secure && ["AXTextArea", "AXTextField", "AXComboBox"].contains($0.role)
                && search($0.label)
        }.map(\.ref) == [ref]
    }
}

enum GoalTarget {
    static func acceptsWindow(kind: String, sameProcess: Bool, sameWindow: Bool,
                              expected: SHA256.Digest?, current: @autoclosure () -> String?) -> Bool {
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
        guard let document = current() else { return false }
        return expected == SHA256.hash(data: Data(document.utf8))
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

    func finished(visited: Int, queued: Int, elapsed: TimeInterval) -> Bool {
        complete && visited == queued && elapsed < Self.budget
    }
}

/// A refresh may invalidate the current target. Only an authorized transition
/// can bind it again, even if the same handle or range reappears later.
struct ImplicitEditor<Field: Equatable> {
    private(set) var field: Field?
    private(set) var selection: NSRange?

    mutating func bind(_ field: Field?, selection: NSRange?) {
        self.field = field
        self.selection = selection
    }

    func matches(_ current: Field?, selection: NSRange?) -> Bool {
        field != nil && current == field && self.selection == selection
    }

    mutating func observe(_ current: Field?, selection: NSRange?) {
        if !matches(current, selection: selection) { bind(nil, selection: nil) }
    }
}
