import Foundation

/// Only an explicit, complete value can identify a fact. Never interpret stored
/// text as another request, an app name, a selection or an approval.
enum MemoryMutation: Equatable {
    enum Scope { case conversation, appNote }

    case change(Scope, target: String, replacement: String?)
    case confirm(String)
    case cancel
    case invalid

    /// nil belongs to another route. Keep malformed memory requests local too.
    static func parse(_ text: String, reviewing: Bool = false) -> Self? {
        let command = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = command.replacingOccurrences(
            of: #"(?i)^(?:(?:hey +)?(?:pip|canopy)[, ]+)?(?:(?:can|could|would) +you +)?(?:please +)?"#, with: "", options: .regularExpression
        )
        if reviewing {
            // A generic follow-up must not stage an unrelated task from history.
            if TaskFollowUp(body) == .proceed { return .invalid }
            // Keep short-reply punctuation separate from the one-use confirmation grammar.
            if let reply = body.lowercased().wholeMatch(of: #/(cancel|no|yes|confirm)[\h.!?…。！？।]*/#) {
                return reply.1 == "cancel" || reply.1 == "no" ? .cancel : .invalid
            }
        }
        if let match = body.wholeMatch(of: #/confirm memory change ([a-f0-9]{6})[.!]?/#.ignoresCase()) {
            return .confirm(match.1.lowercased())
        }
        if body.wholeMatch(of: #/cancel memory change[.!]?/#.ignoresCase()) != nil { return .cancel }
        let control = #/^(?:forget\b|(?:cancel|confirm)\s+(?:the\s+)?memory\b)/#.ignoresCase()
        // Inspect the object of the verb, never words in an editor's replacement text.
        let mutation = #/^(?:delete|remove|erase|clear|correct|edit|update|change|replace)\s+/#.ignoresCase()
        let subject = #/^(?:(?:all|of|my|the|this|that|saved|remembered)\s+)*(?:memor(?:y|ies)|facts?|app\s+notes?|what you remember)\b/#.ignoresCase()
        if !body.contains(control) {
            guard let action = body.prefixMatch(of: mutation),
                  body[action.range.upperBound...].prefixMatch(of: subject) != nil else { return nil }
        }
        guard body.utf8.count <= 8_192, !body.contains(where: \.isNewline) else { return .invalid }

        // Match smart quotes from the editor as well as straight quotes.
        let normalized = body.replacingOccurrences(of: "“", with: "\"").replacingOccurrences(of: "”", with: "\"")
        let verb = #/^(forget|delete|remove|erase|correct|edit|update|change|replace)\s+/#.ignoresCase()
        guard let action = normalized.prefixMatch(of: verb) else { return .invalid }
        let deleting = ["forget", "delete", "remove", "erase"].contains(action.1.lowercased())
        var rest = normalized[action.range.upperBound...]
        let scope: Scope
        let scopeLabel = #/^(?:(?:my|the)\s+)?(app note|(?:saved |remembered )?(?:memory|fact))\s+/#.ignoresCase()
        if let label = rest.prefixMatch(of: scopeLabel) {
            scope = label.1.lowercased() == "app note" ? .appNote : .conversation
            rest = rest[label.range.upperBound...]
        } else if action.1.lowercased() == "forget" {
            scope = .conversation
            if rest.lowercased().hasPrefix("that ") { rest = rest.dropFirst(5) }
        } else { return .invalid }

        if deleting, let value = rest.wholeMatch(of: #/"([^"]+)"[.!?]?/#) {
            return .change(scope, target: String(value.1), replacement: nil)
        }
        if !deleting, let pair = rest.wholeMatch(of: #/"([^"]+)"\s+(?:to|with)\s+"([^"]+)"[.!?]?/#.ignoresCase()) {
            return .change(scope, target: String(pair.1), replacement: String(pair.2))
        }
        return .invalid
    }
}
