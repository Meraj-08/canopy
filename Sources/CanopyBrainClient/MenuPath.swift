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

    /// One menu or menu item as read from the app. A menu has no title of its own.
    struct Entry<Node> {
        var title: String?
        var children: [Node] = []
        var matches = false
    }

    /// The one matching item below these headings, with every title above it.
    /// Nil when an entry cannot be read, a title on the way is blank, or two items match.
    static func only<Node>(below headings: [(title: String, menu: Node)],
                           read: (Node) -> Entry<Node>?) -> (item: Node, heading: String, parents: [String])? {
        var pending = headings.map { (node: $0.menu, path: [$0.title]) }
        var match: (item: Node, heading: String, parents: [String])?
        while let (node, path) = pending.popLast() {
            guard let entry = read(node) else { return nil }
            let below = entry.title.map { path + [$0] } ?? path
            pending += entry.children.map { ($0, below) }
            guard entry.matches else { continue }
            guard match == nil, below.count > path.count,
                  below.allSatisfy({ !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
            match = (node, path[0], Array(path.dropFirst()))
        }
        return match
    }

    /// A plain name can mean something else inside a submenu, such as an app
    /// under Share. Only display and text style submenus keep it plain.
    static func risk(_ item: RiskControl, parents: [String]) -> ActionRisk {
        guard !parents.isEmpty else { return .drivePress(item) }
        var item = item
        if item.menuParents.isEmpty { item.menuParents = parents }
        item.hints += parents
        let known: Set<String> = ["view", "zoom", "sort by", "font", "text", "alignment", "format", "find"]
        guard parents.allSatisfy({ known.contains($0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".… "))) })
        else { return ActionRisk.drivePress(item).raised(to: .ask("This item is inside another menu, so its name may not say everything.")) }
        return .drivePress(item)
    }
}
