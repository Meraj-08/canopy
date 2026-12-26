import ApplicationServices
import Foundation

/// How much a control matters when a window has more than Canopy can list.
enum AXFormRank: Int, Comparable {
    /// Text fields, choices and the other inputs that make up a form.
    case field
    /// Buttons and tabs, which submit or move through one.
    case button
    /// Tables, lists and outlines. They hold the selection.
    case collection
    /// Links, menus, scroll areas and everything else.
    case other

    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    static let collections: Set<String> = ["AXTable", "AXOutline", "AXList", "AXGrid", "AXBrowser"]
    private static let fields: Set<String> = [
        "AXTextField", "AXTextArea", "AXComboBox", "AXCheckBox", "AXRadioButton", "AXPopUpButton",
        "AXSlider", "AXIncrementor", "AXSecureTextField", "AXSwitch"
    ]

    init(role: String) {
        if Self.fields.contains(role) { self = .field }
        else if ["AXButton", "AXMenuButton", "AXTab"].contains(role) { self = .button }
        else if Self.collections.contains(role) { self = .collection }
        else { self = .other }
    }

    /// The first `limit` controls by rank, returned in their original order.
    /// A window within the limit is unchanged.
    static func choose<Node: Hashable>(_ nodes: [Node], limit: Int, focused: Node? = nil,
                                       role: (Node) -> String) -> [Node] {
        guard nodes.count > limit else { return nodes }
        let ranked = nodes.enumerated().map { index, node in
            (index: index, rank: node == focused ? -1 : Self(role: role(node)).rawValue)
        }
        let kept = ranked.sorted { ($0.rank, $0.index) < ($1.rank, $1.index) }.prefix(max(0, limit))
        return kept.map(\.index).sorted().map { nodes[$0] }
    }
}

extension AXTraversal where Node: Hashable {
    private static var leaves: Set<String> {
        ["AXStaticText", "AXImage", "AXHeading", "AXScrollBar", "AXValueIndicator", "AXSplitter",
         "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXSlider", "AXIncrementor", "AXButton"]
    }
    private static var repeated: Set<String> { ["AXRow", "AXOutlineRow", "AXCell", "AXColumn"] }

    /// The usual scan, plus the form controls it had no room for.
    ///
    /// Nothing the usual scan reads is dropped, so every safety check still
    /// sees at least the same nodes. A window over the limit stays `truncated`
    /// and keeps blocking input. The extra controls let the planner see it.
    /// The second pass runs only for windows that hit the limit. It looks at
    /// sections before table rows, so a long table cannot hide a form.
    ///
    /// Past `base` nodes the usual scan goes on only while `withinGrowth`. A slow
    /// app then ends `truncated` with time left to check what was read, instead
    /// of losing the whole observation.
    static func scanForForms(_ root: Node, limit: Int, base: Int = .max, extra: Int = 160, withinBudget: () -> Bool,
                             withinGrowth: () -> Bool = { true },
                             withinDiscovery: () -> Bool, role: (Node) -> String,
                             children: (Node, Int) -> (nodes: [Node], status: AXScanStatus)) -> Self {
        var known: [Node: [Node]] = [:]
        var full = false
        let usual = scan([root], limit: limit, keepGoing: { read in
            guard withinBudget() else { return false }
            guard read < base || withinGrowth() else { full = true; return false }
            return true
        }) { node, room in
            let branch = children(node, room)
            if branch.status == .complete { known[node] = branch.nodes }
            if branch.status == .truncated { full = true }
            return branch
        }
        guard full, extra > 0, withinBudget(), withinDiscovery() else { return usual }

        let visits = limit * 4
        let present = Set(usual.nodes)
        var seen: Set<Node> = [root]
        var sections = [root], rows: [Node] = []
        var nextSection = 0, nextRow = 0
        var found: [AXFormRank: [Node]] = [:]
        while seen.count < visits, withinBudget(), withinDiscovery() {
            let node: Node
            if nextSection < sections.count {
                node = sections[nextSection]
                nextSection += 1
            } else if nextRow < rows.count {
                node = rows[nextRow]
                nextRow += 1
            } else { break }
            for child in known[node] ?? children(node, min(limit, visits - seen.count)).nodes {
                guard withinBudget(), withinDiscovery() else { break }
                guard seen.insert(child).inserted else { continue }
                let name = role(child)
                let rank = AXFormRank(role: name)
                if rank != .other, !present.contains(child) { found[rank, default: []].append(child) }
                if repeated.contains(name) { rows.append(child) }
                else if !leaves.contains(name) { sections.append(child) }
            }
        }
        let late = [AXFormRank.field, .button, .collection].flatMap { found[$0] ?? [] }.prefix(extra)
        return .init(nodes: usual.nodes + late, status: usual.status)
    }
}
