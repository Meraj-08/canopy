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

/// A requested press number is display context only. It cannot identify a
/// control, lower risk, replace an approval or authorize another press.
struct PressContext {
    let place: String?
    let mark: CGRect?
    let needsReview: Bool

    init(index: Int?, total: Int?, repeated: Bool, row: AXSameLabel?, frame: CGRect?, hasFields: Bool = false) {
        let numbered = hasFields || index != nil || total != nil
        let valid = index.flatMap { i in
            total.flatMap { n in (2...20).contains(n) && i > 0 && i <= n ? "Press \(i) of \(n)" : nil }
        }
        needsReview = repeated || (numbered && (valid == nil || index != 1))
        let step = valid ?? (needsReview ? "Repeated press. Count unavailable" : nil)
        let lines = [step, row?.place].compactMap { $0 }
        place = lines.isEmpty ? nil : lines.joined(separator: "\n")
        mark = place == nil ? nil : frame
    }
}
