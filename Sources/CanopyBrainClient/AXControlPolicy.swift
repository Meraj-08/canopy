import Foundation

/// A semantic press is allowed only for familiar presentation settings.
/// State must be readable before dispatch and support exact, binary readback.
enum AXControlPolicy {
    /// Inspect static copy locally. Only a fixed, disabled marker may cross the wire.
    static func humanCheck(in text: String) -> Bool {
        let normalized = text.prefix(1024).lowercased().split(whereSeparator: \.isWhitespace)
            .joined(separator: " ").replacingOccurrences(of: "’", with: "'")
        return normalized.range(
            of: #"\b(?:re|h)?captcha\b|\b(?:verify|confirm)(?: that)? you(?:'re| are) (?:a )?human\b|\b(?:checking your browser|human verification|security challenge|i'm not a robot)\b"#,
            options: .regularExpression
        ) != nil || normalized.contains("आप इंसान हैं") || normalized.contains("मैं रोबोट नहीं")
    }

    private static let appearanceOptions: Set<String> = [
        "show toolbar", "show sidebar", "show ruler", "show line numbers", "show invisibles",
        "show grid", "wrap lines", "bold", "italic", "underline", "light mode", "dark mode",
        "list view", "icon view"
    ]

    static func uniqueRef(matching label: String, in elements: [AXElementSnapshot]) -> Int? {
        guard !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              label.count <= 96, !label.uppercased().contains("[REDACTED") else { return nil }
        let matches = elements.filter { $0.label == label }
        guard matches.count == 1, let match = matches.first, !match.secure else { return nil }
        return match.ref
    }

    static func expectedState(for action: DesktopAction, snapshot: AXElementSnapshot,
                              elements: [AXElementSnapshot], observed: Int, current: Int) -> Int? {
        guard action.kind == "ax_press" || action.kind == "click",
              action.args.x == nil, action.args.y == nil,
              action.args.count ?? 1 == 1, action.args.button ?? "left" == "left",
              action.element == snapshot.ref, snapshot.enabled, !snapshot.secure,
              observed == current, current == 0 || current == 1,
              appearanceOptions.contains(snapshot.label.lowercased()),
              uniqueRef(matching: snapshot.label, in: elements) == snapshot.ref else { return nil }
        switch snapshot.role {
        case "AXCheckBox": return 1 - current
        case "AXRadioButton" where current == 0: return 1
        default: return nil
        }
    }
}
