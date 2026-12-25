import Foundation

/// "Font > Bold" names an item inside a submenu. Submenus are read, never opened.
enum MenuPath {
    static func steps(_ name: String) -> [String]? {
        let parts = name.components(separatedBy: " > ").map { $0.trimmingCharacters(in: .whitespaces) }
        return (2...4).contains(parts.count) && parts.allSatisfy { !$0.isEmpty } ? parts : nil
    }

    /// The one item with this title. Planners often drop the ellipsis, but the
    /// full native title is what gets classified.
    static func match(_ title: String, in titles: [String]) -> Int? {
        func plain(_ title: String) -> String { title.trimmingCharacters(in: CharacterSet(charactersIn: ".… ")) }
        let exact = titles.indices.filter { titles[$0] == title }
        let named = !exact.isEmpty || plain(title).isEmpty ? exact : titles.indices.filter { plain(titles[$0]) == plain(title) }
        return named.count == 1 ? named[0] : nil
    }

    /// A plain name can mean something else inside a submenu, such as an app
    /// under Share. Only display and text style submenus keep it plain.
    static func risk(_ item: RiskControl, parents: [String]) -> ActionRisk {
        guard !parents.isEmpty else { return .drivePress(item) }
        var item = item
        item.hints += parents
        let known: Set<String> = ["view", "zoom", "sort by", "font", "text", "alignment", "format", "find"]
        guard parents.allSatisfy({ known.contains($0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".… "))) })
        else { return ActionRisk.drivePress(item).raised(to: .ask("This item is inside another menu, so its name may not say everything.")) }
        return .drivePress(item)
    }
}
