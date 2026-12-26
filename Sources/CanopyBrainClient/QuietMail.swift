import AppKit
import ApplicationServices
import Foundation

/// Section 5: typing and saving an unsent Mail draft created by this task.
/// Reply, forward and existing drafts always ask.
enum QuietMail {
    struct Recipients: Equatable, Sendable {
        /// Nil means the field is hidden or unreadable, which always asks.
        var to: String?
        var cc: String?
        var bcc: String?

        var allReadableAndEmpty: Bool {
            guard let to, let cc, let bcc else { return false }
            return to.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                cc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                bcc.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    enum FieldKind: Equatable, Sendable {
        case subject
        case body
        case address
        case other
    }

    private static let addressWords: Set<String> = ["to", "cc", "bcc", "recipient", "recipients", "from", "reply"]

    static func classify(_ field: RiskControl) -> FieldKind {
        let names = ([field.label] + field.hints).map { ActionRisk.normalized($0) }
        let words = Set(names.flatMap { ActionRisk.words($0) })
        if !words.isDisjoint(with: addressWords) { return .address }
        if field.role == "AXTextField", names.contains(where: { $0 == "subject" || $0 == "subject:" }) {
            return .subject
        }
        if field.role == "AXTextArea" || field.role == "AXWebArea" {
            return .body
        }
        return .other
    }

    /// Only a brand-new compose window made by File > New Message with empty
    /// readable To/Cc/Bcc and an empty Subject qualifies. A Reply or Forward
    /// window has recipients or a pre-filled subject and never qualifies.
    static func captureNewWindow<Window: Hashable>(
        before: [Window], after: [Window], focused: Window?,
        recipients: Recipients, initialSubject: String?
    ) -> Window? {
        let added = after.filter { !before.contains($0) }
        guard added.count == 1, let win = added.first, focused == win,
              recipients.allReadableAndEmpty,
              let subject = initialSubject,
              subject.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return win
    }

    /// `allowWebBody` stays false until live-Mac verification confirms exact AX
    /// readback on Mail's WebKit compose body (spec item 5 check).
    static func allowsText(
        _ text: String, into field: RiskControl, replaces: Bool,
        madeByTask: Bool, appleSigned: Bool, windowClear: Bool,
        recipients: Recipients, allowWebBody: Bool = false
    ) -> Bool {
        guard madeByTask, appleSigned, windowClear, !replaces,
              field.bundle == "com.apple.mail", field.surface == .window,
              !field.secure, !field.sensitiveWord, recipients.allReadableAndEmpty else { return false }
        let kind = classify(field)
        switch kind {
        case .subject:
            guard !field.web, field.page == nil else { return false }
            // Subject is single-line: Return or Tab must still ask.
            guard !text.unicodeScalars.contains(where: { ["\n", "\r", "\t", "\u{2028}", "\u{2029}"].contains($0) }) else {
                return false
            }
            return plainTextAllowed(text, into: field)
        case .body:
            if field.web && !allowWebBody { return false }
            // In Mail body, newline only adds a line; tabs, CR, secrets and > 2048 chars still ask.
            let line = text.replacingOccurrences(of: "\n", with: " ")
            return plainTextAllowed(line, into: field)
        case .address, .other:
            return false
        }
    }

    private static func plainTextAllowed(_ text: String, into field: RiskControl) -> Bool {
        // Validate text against TextEdit's non-live rules so codes, secrets,
        // bidi overrides, control characters and > 2048 chars still ask/refuse.
        var checkField = field
        checkField.bundle = "com.apple.TextEdit"
        checkField.role = "AXTextArea"
        checkField.web = false
        checkField.page = nil
        return ActionRisk.text(text, into: checkField, replaces: false) == .run
    }

    static func allowsSave(
        _ item: RiskControl, madeByTask: Bool, appleSigned: Bool,
        windowClear: Bool, recipients: Recipients
    ) -> Bool {
        guard madeByTask, appleSigned, windowClear, recipients.allReadableAndEmpty,
              item.bundle == "com.apple.mail", item.role == "AXMenuItem",
              item.surface == .menu, item.menuBar == "File", item.label == "Save",
              !item.web, !item.isChoice, !item.sensitiveWord else { return false }
        return true
    }

    static let savedReceipt = "Saved a draft in Mail."
}
