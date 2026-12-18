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
