import Foundation

/// Only actions with a predictable, directly readable change qualify. In
/// particular, a menu item is not safe merely because its title looks familiar.
enum AXPresentationPolicy {
    private static let viewToggles = [
        "Toolbar", "Sidebar", "Status Bar", "Path Bar", "Tab Bar", "Ruler", "Grid",
        "Invisibles", "Line Numbers", "Preview", "Bookmarks Bar", "Favorites Bar",
        "Formatting Bar", "Bookmarks Sidebar", "Navigator"
    ]

    static func inverseTitle(_ title: String) -> String? {
        for noun in viewToggles {
            if title == "Show " + noun { return "Hide " + noun }
            if title == "Hide " + noun { return "Show " + noun }
        }
        return nil
    }

    static func inverseMenu(section: String, item: String) -> String? {
        guard section == "View" else { return nil }
        return inverseTitle(item)
    }

    static func acceptsPress(_ action: DesktopAction, snapshot: AXElementSnapshot,
                             elements: [AXElementSnapshot]) -> Bool {
        isSinglePress(action, snapshot: snapshot, elements: elements)
            && (snapshot.role == "AXButton" || snapshot.role == "AXMenuButton")
            && inverseTitle(snapshot.label) != nil
    }

    private static func isSinglePress(_ action: DesktopAction, snapshot: AXElementSnapshot,
                                      elements: [AXElementSnapshot]) -> Bool {
        guard action.kind == "click" || action.kind == "ax_press",
              action.args.x == nil, action.args.y == nil, action.args.button ?? "left" == "left",
              action.args.count ?? 1 == 1, snapshot.enabled, !snapshot.secure,
              action.element == snapshot.ref,
              AXControlPolicy.uniqueRef(matching: snapshot.label, in: elements) == snapshot.ref
        else { return false }
        return true
    }

    enum Section: Equatable {
        case disclosure, tab

        init?(role: String, subrole: String) {
            switch (role, subrole) {
            case ("AXDisclosureTriangle", _): self = .disclosure
            case ("AXTab", _), ("AXRadioButton", "AXTabButton"): self = .tab
            default: return nil
            }
        }

        func target(for action: DesktopAction, snapshot: AXElementSnapshot, elements: [AXElementSnapshot],
                    observed: Bool, current: Bool) -> Bool? {
            guard observed == current, isSinglePress(action, snapshot: snapshot, elements: elements) else { return nil }
            switch self {
            case .disclosure:
                guard snapshot.role == "AXDisclosureTriangle",
                      ["Details", "More Details", "Options", "More Options", "Appearance", "Layout",
                       "Formatting", "Preview", "Inspector", "General", "Display", "View Options"]
                        .contains(snapshot.label) else { return nil }
                return !current
            case .tab:
                guard !current, ["AXTab", "AXRadioButton"].contains(snapshot.role),
                      ["General", "Appearance", "View", "Layout", "Display", "Preview", "Editor",
                       "Text", "Formatting", "Fonts", "Colors", "Style", "Inspector", "Sidebar",
                       "Advanced", "New Document", "Open and Save"].contains(snapshot.label) else { return nil }
                return true
            }
        }
    }

    private static let choices: [String: Set<String>] = [
        "Appearance": ["Dark", "Light", "Auto", "System"],
        "Theme": ["Dark", "Light", "System"],
        "Icon Size": ["Small", "Medium", "Large"],
        "Text Size": ["Small", "Medium", "Large", "Extra Large"],
        "View": ["List", "Icons", "Columns", "Gallery", "Grid"],
        "Layout": ["List", "Grid", "Compact", "Comfortable"],
        "Zoom": ["25%", "50%", "75%", "100%", "125%", "150%", "175%", "200%", "Fit"],
        "Sort By": ["Name", "Size", "Kind", "Date Modified", "Date Created", "Date Added"],
        "Alignment": ["Left", "Center", "Right", "Justified"]
    ]

    static func acceptsSelection(label: String, current: String, requested: String) -> Bool {
        guard let allowed = choices[label], current != requested else { return false }
        return allowed.contains(current) && allowed.contains(requested)
    }

    /// A slider is moved in its native value domain. Pixel coordinates are
    /// never interpreted as mouse events or inferred as a cross-window drop.
    struct Slider: Equatable {
        let minimum: Double
        let maximum: Double
        let value: Double

        var tolerance: Double { max(1e-9, abs(maximum - minimum) * 1e-6) }

        func destination(label: String, percent: String) -> Double? {
            guard ["Zoom", "Magnification", "Text Size", "Icon Size", "Font Size", "Thumbnail Size"].contains(label),
                  minimum.isFinite, maximum.isFinite, value.isFinite, minimum < maximum,
                  minimum <= value, value <= maximum, (maximum - minimum).isFinite,
                  let number = Int(percent), String(number) == percent, (0...100).contains(number)
            else { return nil }
            let expected = minimum + (maximum - minimum) * (Double(number) / 100)
            guard expected.isFinite, abs(value - expected) > tolerance else { return nil }
            return expected
        }
    }

    /// AXSelectedTextRange uses UTF-16 offsets. All boundaries below are
    /// derived from Swift grapheme indices, including for emoji and Hindi.
    static func editorRange(_ current: NSRange, in value: String) -> Range<String.Index>? {
        guard value.utf16.count <= 1_000_000, current.location >= 0, current.length >= 0,
              current.location <= value.utf16.count, current.length <= value.utf16.count - current.location,
              let lo = String.Index(value.utf16.index(value.utf16.startIndex, offsetBy: current.location), within: value),
              let hi = String.Index(value.utf16.index(value.utf16.startIndex, offsetBy: NSMaxRange(current)), within: value)
        else { return nil }
        return lo..<hi
    }

    static func selection(keys: String, value: String, current: NSRange) -> NSRange? {
        guard let valid = editorRange(current, in: value) else { return nil }
        let lo = valid.lowerBound, hi = valid.upperBound
        var start = lo, end = hi
        let chord = keys.lowercased()
        switch chord {
        case "cmd+a", "command+a":
            start = value.startIndex
            end = value.endIndex
        case "left", "shift+left":
            if lo == hi || chord.hasPrefix("shift") {
                guard lo > value.startIndex else { return nil }
                start = value.index(before: lo)
            }
            if chord == "left" { end = start }
        case "right", "shift+right":
            if lo == hi || chord.hasPrefix("shift") {
                guard hi < value.endIndex else { return nil }
                end = value.index(after: hi)
            }
            if chord == "right" { start = end }
        case "cmd+up", "cmd+shift+up", "shift+cmd+up":
            start = value.startIndex
            if chord == "cmd+up" { end = start }
        case "cmd+down", "cmd+shift+down", "shift+cmd+down":
            end = value.endIndex
            if chord == "cmd+down" { start = end }
        case "cmd+left", "cmd+shift+left", "shift+cmd+left":
            start = value[..<lo].lastIndex(where: { $0.isNewline }).map { value.index(after: $0) } ?? value.startIndex
            if chord == "cmd+left" { end = start }
        case "cmd+right", "cmd+shift+right", "shift+cmd+right":
            end = value[hi...].firstIndex(where: { $0.isNewline }) ?? value.endIndex
            if chord == "cmd+right" { start = end }
        default: return nil
        }
        let result = NSRange(start..<end, in: value)
        return result != current ? result : nil
    }
}
