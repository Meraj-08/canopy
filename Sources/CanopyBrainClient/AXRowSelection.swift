import Foundation

/// When Pip may select a row without asking. Selecting is undone by selecting
/// something else, but in some apps it also opens, marks as read or plays.
enum AXRowSelection {
    /// Here a selection only shows the item.
    static let quietApps: Set<String> = [
        "com.apple.finder", "com.apple.Notes", "com.apple.reminders", "com.apple.Preview", "com.apple.systempreferences"
    ]

    static func risk(bundle: String, row: AXElementSnapshot, name: String, selected: Int, dialog: Bool) -> ActionRisk {
        guard !ActionRisk.protected(bundle), !row.secure, row.enabled else { return .refuse("Canopy cannot select this row.") }
        // Nothing readable to match, so nobody could tell which row this is.
        guard !ActionRisk.words(name).isEmpty || name.unicodeScalars.contains(where: { $0.properties.isEmojiPresentation }),
              !row.label.isEmpty else { return .refuse("This row has no readable name.") }
        guard quietApps.contains(bundle), !dialog else {
            return .ask("Selecting a row can open it or change it in this app.")
        }
        if ActionRisk.disguised(name) { return .ask("This row's name may not be what it looks like.") }
        if let twin = row.sameLabel, !twin.distinct { return .ask("More than one row has this name.") }
        if row.ambiguous == true, row.sameLabel == nil { return .refuse("More than one row has this name.") }
        if selected > 1 { return .ask("This replaces the rows you have selected.") }
        return .run
    }
}
