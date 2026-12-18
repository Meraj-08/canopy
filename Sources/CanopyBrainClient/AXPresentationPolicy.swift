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

    private enum Direction: String {
        case left, right, up, down

        var backward: Bool { self == .left || self == .up }
        var vertical: Bool { self == .up || self == .down }
    }

    private struct Navigation {
        enum Modifier { case none, option, command }
        let arrow: Direction
        let modifier: Modifier
        let extend: Bool
        let count: Int

        init?(_ keys: String) {
            let parts = keys.components(separatedBy: " ")
            guard let chord = parts.first, parts.count <= 2 else { return nil }
            var keys = chord.components(separatedBy: "+")
            guard let direction = keys.popLast(), let arrow = Direction(rawValue: direction) else { return nil }
            self.arrow = arrow
            extend = keys.contains("shift")
            if let index = keys.firstIndex(of: "shift") { keys.remove(at: index) }
            switch keys {
            case []: modifier = .none
            case ["option"], ["alt"], ["opt"]: modifier = .option
            case ["cmd"], ["command"]: modifier = .command
            default: return nil
            }
            if parts.count == 2 {
                guard modifier != .command, let n = Int(parts[1].dropFirst()),
                      (2...20).contains(n), parts[1] == "x" + String(n) else { return nil }
                count = n
            } else { count = 1 }
        }
    }

    /// Use Foundation's Unicode word segmentation rather than splitting on
    /// spaces. Do not move into a partial grapheme, even for unusual scripts.
    private static func wordBoundary(in value: String, from position: String.Index,
                                     backward: Bool, count: Int) -> String.Index? {
        let range = backward ? value.startIndex..<position : position..<value.endIndex
        var options: String.EnumerationOptions = [.byWords, .substringNotRequired]
        if backward { options.insert(.reverse) }
        var remaining = count
        var destination: String.Index?
        value.enumerateSubstrings(in: range, options: options) { _, word, _, stop in
            remaining -= 1
            if remaining == 0 {
                destination = backward ? word.lowerBound : word.upperBound
                stop = true
            }
        }
        return destination
    }

    /// AX text provides logical lines rather than displayed, wrapped rows.
    /// CRLF is a single Character. U+2028 is a line break within a paragraph.
    private static func boundary(in value: String, from position: String.Index,
                                 backward: Bool, paragraph: Bool = false) -> String.Index {
        func separator(_ char: Character) -> Bool {
            char.isNewline && (!paragraph || char != "\u{2028}")
        }
        if backward {
            return value[..<position].lastIndex(where: separator).map { value.index(after: $0) } ?? value.startIndex
        }
        return value[position...].firstIndex(where: separator) ?? value.endIndex
    }

    private static func vertical(in value: String, from position: String.Index,
                                 navigation: Navigation) -> String.Index? {
        let backward = navigation.arrow.backward
        if navigation.modifier == .command { return backward ? value.startIndex : value.endIndex }
        let paragraph = navigation.modifier == .option
        let column = paragraph ? 0 : value.distance(from: boundary(in: value, from: position, backward: true),
                                                   to: position)
        var cursor = position
        for _ in 0..<navigation.count {
            let edge = boundary(in: value, from: cursor, backward: backward, paragraph: paragraph)
            if paragraph && edge != cursor {
                cursor = edge
                continue
            }
            guard edge != (backward ? value.startIndex : value.endIndex) else { return nil }
            let adjacent = value.index(edge, offsetBy: backward ? -1 : 1)
            if paragraph {
                cursor = boundary(in: value, from: adjacent, backward: backward, paragraph: true)
            } else {
                let start = backward ? boundary(in: value, from: adjacent, backward: true) : adjacent
                let end = backward ? adjacent : boundary(in: value, from: adjacent, backward: false)
                cursor = value.index(start, offsetBy: column, limitedBy: end) ?? end
            }
        }
        return cursor
    }

    enum SelectionDecision {
        case change(NSRange)
        case unknownDirection
        case unsupported
    }

    static func selection(keys: String, value: String, current: NSRange) -> NSRange? {
        guard case .change(let range) = selectionDecision(keys: keys, value: value, current: current)
        else { return nil }
        return range
    }

    /// Resolve all repetitions against one immutable input. A request past the
    /// boundary fails as a whole. The client makes at most one AX range write.
    static func selectionDecision(keys: String, value: String, current: NSRange) -> SelectionDecision {
        guard keys.utf8.count <= 48, let valid = editorRange(current, in: value) else { return .unsupported }
        let keys = keys.lowercased()
        if keys == "cmd+a" || keys == "command+a" {
            let all = NSRange(value.startIndex..<value.endIndex, in: value)
            return current == all ? .unsupported : .change(all)
        }
        guard let navigation = Navigation(keys) else { return .unsupported }
        // AX exposes neither the active edge nor a selection generation. Even
        // identical text and range cannot prove continuity across dispatches.
        if navigation.extend && !valid.isEmpty { return .unknownDirection }
        let backward = navigation.arrow.backward
        let origin = backward ? valid.lowerBound : valid.upperBound
        let destination: String.Index?
        if navigation.arrow.vertical {
            destination = vertical(in: value, from: origin, navigation: navigation)
        } else {
            switch navigation.modifier {
            case .command:
                destination = boundary(in: value, from: origin, backward: backward)
            case .option:
                destination = wordBoundary(in: value, from: origin, backward: backward, count: navigation.count)
            case .none:
                let collapse = !valid.isEmpty && !navigation.extend
                let steps = navigation.count - (collapse ? 1 : 0)
                destination = value.index(origin, offsetBy: backward ? -steps : steps,
                                          limitedBy: backward ? value.startIndex : value.endIndex)
            }
        }
        guard let destination, destination.samePosition(in: value) != nil else { return .unsupported }
        let start = navigation.extend && !backward ? valid.lowerBound : destination
        let end = navigation.extend && backward ? valid.upperBound : destination
        guard start <= end else { return .unsupported }
        let result = NSRange(start..<end, in: value)
        return result != current ? .change(result) : .unsupported
    }
}
