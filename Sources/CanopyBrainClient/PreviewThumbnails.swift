import AppKit

/// The menu selection is the readback. A changed mark alone has no direction.
enum PreviewThumbnails {
    enum Selection { case selected, unselected }

    static func selection(status: AXError, mark: String?) -> Selection? {
        switch status {
        case .success where mark == "✓": return .selected
        case .success where mark == "", .noValue where mark == nil: return .unselected
        default: return nil
        }
    }

    static func uniqueItem(_ titles: [String], index: Int) -> Bool {
        guard titles.indices.contains(index), titles[index] == "Thumbnails" else { return false }
        return titles.indices.allSatisfy {
            $0 == index || titles[$0].trimmingCharacters(in: CharacterSet(charactersIn: ".… ")).lowercased() != "thumbnails"
        }
    }

    /// AX calls can block. Both sides of a read must still belong to this command.
    static func read(current: () -> Bool, sample: () -> Selection?) -> Selection? {
        guard current(), let value = sample(), current() else { return nil }
        return value
    }

    static func precommit(_ selection: Selection?) -> DesktopResult? {
        switch selection {
        case .selected: return .inspection("AX Preview Thumbnails already checked")
        case .unselected: return nil
        case nil: return .refused("Could not establish the Preview sidebar selection.")
        }
    }

    static func effect(_ selection: Selection?) -> GeneralAction.Effect {
        selection == .selected ? .verified("AX Preview Thumbnails checked") : .none
    }
}
