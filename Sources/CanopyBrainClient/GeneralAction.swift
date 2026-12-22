import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// What the user is asked before one risky input. Built only from facts the
/// Mac reports. The planner's reasoning is never shown as a reason to agree.
package struct ActionConfirmation: Equatable, Sendable {
    package let app: String
    package let title: String
    package let detail: String
    package let reason: String
    /// Which one is meant when several controls share the name.
    package var place: String?
    /// Its frame on screen, from the top left, to outline while the question is open.
    package var mark: CGRect?
    /// The exact text to be typed, shown in full.
    package var text: String?
    /// For a pixel click: the shared image and the exact point in it.
    package var picture: Picture?

    package struct Picture: Equatable, Sendable {
        package let jpeg: Data
        package let point, size: CGPoint
    }

    /// The window, and for a link the address the answer is about.
    static func detail(window: String, control: RiskControl? = nil) -> String {
        let title = quoted(window)
        guard let control, control.role == "AXLink" else { return title }
        return title + "\nOpens " + (control.url.map { quoted($0, limit: 600) } ?? "an address Canopy cannot read")
    }

    /// Labels are untrusted. Show them on one line, bounded and without
    /// characters that could hide or reorder part of the text.
    static func quoted(_ text: String, limit: Int = 160) -> String {
        var clean = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.properties.generalCategory {
            case .control, .lineSeparator, .paragraphSeparator: clean.append(" ")
            case .format where scalar.value != 0x200C && scalar.value != 0x200D: continue
            default: clean.append(scalar)
            }
        }
        let line = String(clean).split(separator: " ").joined(separator: " ")
        return line.isEmpty ? "(no name)" : "“" + (line.count > limit ? line.prefix(limit) + "…" : line) + "”"
    }
}
