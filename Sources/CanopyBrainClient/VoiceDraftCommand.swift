import Foundation

/// A bounded suggestion, never a transcript or argument supplied by recognition.
public enum VoiceDraftCommand: String, CaseIterable, Sendable {
    case calculator = "open_calculator"
    case finder = "open_finder"
    case notes = "open_notes"
    case preview = "open_preview"
    case safari = "open_safari"
    case textEdit = "open_textedit"
    case scrollUp = "scroll_up"
    case scrollDown = "scroll_down"

    package var text: String {
        switch self {
        case .calculator: "Open Calculator"
        case .finder: "Open Finder"
        case .notes: "Open Notes"
        case .preview: "Open Preview"
        case .safari: "Open Safari"
        case .textEdit: "Open TextEdit"
        case .scrollUp: "Scroll up"
        case .scrollDown: "Scroll down"
        }
    }

    package init?(draft: String) {
        let normalized = draft.trimmingCharacters(in: .whitespaces).lowercased()
        guard let match = Self.allCases.first(where: { $0.text.lowercased() == normalized }) else { return nil }
        self = match
    }
}
