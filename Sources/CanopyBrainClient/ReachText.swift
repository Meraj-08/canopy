import ApplicationServices
import Foundation

struct ReachText<ID: Hashable> {
    enum Source: String { case untrustedPage, untrustedApp }
    let source: Source
    var pageTextWasRead: Bool { source == .untrustedPage }
    // Sticky for the remainder of the task, including after a native app read.
    var requiresWebConfirmation: Bool { true }
    let window: ID
    let area: ID
    let bundle: String
    let text: String
    let truncated: Bool
}

extension ReachWindow {
    /// The field ID must come from native user intent, never from the model.
    /// Reading a containing area does not confer access to any editor inside it.
    func readArea(named name: String, for recipient: ReachRecipient, approvedOnlineRecipient: String? = nil,
                  requestedField: ID? = nil, visibleValue: (ID) -> String? = { _ in nil }) -> ReachText<ID>? {
        guard fresh, recipient.allowed(approvedOnlineRecipient: approvedOnlineRecipient),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              WindowCaptureScope.allowsText(name), worded.isEmpty else { return nil }
        let matches = order.filter { nodes[$0]?.name == name }
        guard matches.count == 1, let area = matches.first, visible.contains(area),
              let target = nodes[area], layers.allSatisfy({ path(area).contains($0) }) else { return nil }
        var page = path(area).contains { nodes[$0]?.role == "AXWebArea" }
        var lines = [String]()
        if target.editor {
            guard requestedField == area, ["AXTextField", "AXTextArea", "AXComboBox"].contains(target.role),
                  let value = visibleValue(area), value.utf8.count <= 65536 else { return nil }
            lines.append(value)
        } else {
            var bytes = 0
            for id in order where visible.contains(id) {
                guard let node = nodes[id], node.role == "AXStaticText" else { continue }
                let chain = path(id)
                guard chain.contains(area), !chain.contains(where: { nodes[$0]?.editor == true }) else { continue }
                page = page || chain.contains { nodes[$0]?.role == "AXWebArea" }
                let line = node.staticText.isEmpty ? node.name : node.staticText
                bytes += line.utf8.count + 1
                guard bytes <= 65536 else { return nil }
                if !line.isEmpty { lines.append(line) }
            }
        }
        // Redact before clipping, including credentials spanning adjacent labels.
        let filter = PromptInjectionFilter()
        let raw = lines.joined(separator: "\n")
        guard !raw.isEmpty else { return nil }
        let redacted = filter.redactSecrets(raw).redactedText
        let cleaned = redacted.replacingOccurrences(
            of: #"(?i)\b(?:password|passphrase|secret|bearer|token|api[ _-]?key|authorization)\b[\s:=]+[^\n]+"#,
            with: "[REDACTED]", options: .regularExpression)
        let joined = cleaned.components(separatedBy: .newlines).joined()
        let safe = filter.redactSecrets(joined).redactionCount == 0 ? cleaned : "[REDACTED]"
        var text = ""
        for character in safe {
            guard text.utf8.count + character.utf8.count <= 2048 else { break }
            text.append(character)
        }
        guard fresh, !text.isEmpty else { return nil }
        return ReachText(source: page ? .untrustedPage : .untrustedApp, window: root, area: area,
                         bundle: bundle, text: text, truncated: text.utf8.count < safe.utf8.count)
    }
}

extension ReachAX {
    /// An editor may expose an entire document as AXValue. Never fall back to it.
    static func visibleValue(_ field: AXUIElement) -> String? {
        var range: CFTypeRef?, text: CFTypeRef?
        var span = CFRange()
        guard AXUIElementCopyAttributeValue(field, kAXVisibleCharacterRangeAttribute as CFString, &range) == .success,
              let range, CFGetTypeID(range) == AXValueGetTypeID(),
              AXValueGetValue(range as! AXValue, .cfRange, &span), span.location >= 0, (1...16384).contains(span.length),
              AXUIElementCopyParameterizedAttributeValue(field, kAXStringForRangeParameterizedAttribute as CFString,
                                                        range, &text) == .success,
              let value = text as? String, value.utf16.count == span.length else { return nil }
        return value
    }
}
