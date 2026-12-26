import ApplicationServices
import Foundation

/// What is selected in one table, list or outline, such as files in Finder or
/// a message in Mail. The text is untrusted screen content for the planner. It
/// is never a target for input and never lowers a risk.
public struct AXSelection: Codable, Sendable, Equatable {
    public struct Item: Codable, Sendable, Equatable {
        /// `row`, `cell` or `item`.
        public let kind: String
        /// Place in its container from 1, when the app reports one.
        public let position: Int?
        /// Visible text in reading order. Empty when it was withheld.
        public let text: [String]
        /// The text could be private or was not safe to show.
        public let withheld: Bool
    }

    /// Accessibility role of the container.
    public let container: String
    public let label: String
    /// How many are selected, including those past the listed few.
    public let count: Int
    public let items: [Item]
}

/// Selected children of one container, as the app reports them.
struct AXSelectedNodes<Node> {
    struct Entry {
        let node: Node
        /// Zero-based, as `AXIndex` reports it.
        let index: Int?
    }
    let entries: [Entry]
    let count: Int
}

extension AXSelection {
    static let containerLimit = 4
    static let itemLimit = 8
    private static let candidateLimit = 16
    private static let textLimit = 6
    /// The longest text `Selection.from_wire` in `protocol.py` accepts.
    static let scalarLimit = 160
    private static let nodeLimit = 32

    static func attributes(for role: String) -> [(name: String, kind: String)] {
        switch role {
        case "AXTable", "AXOutline":
            [(kAXSelectedRowsAttribute, "row"), (kAXSelectedCellsAttribute, "cell")]
        case "AXGrid":
            [(kAXSelectedCellsAttribute, "cell"), (kAXSelectedChildrenAttribute, "item")]
        case "AXList", "AXBrowser":
            [(kAXSelectedChildrenAttribute, "item")]
        default: []
        }
    }

    /// Selections among these containers. An unreadable one is left out, never
    /// reported as empty. Running out of time returns what was read in full.
    static func read<Node: Hashable>(in containers: [Node], reader: AXNodeReader<Node>,
                                     withinBudget: () -> Bool) -> [Self] {
        var result: [Self] = []
        for container in containers.prefix(candidateLimit) where result.count < containerLimit {
            guard withinBudget() else { break }
            let role = reader.role(container)
            for (attribute, kind) in attributes(for: role) {
                guard let selected = reader.selected(container, attribute, itemLimit), selected.count > 0,
                      !selected.entries.isEmpty else { continue }
                let items = selected.entries.prefix(itemLimit).map { entry in
                    item(entry, kind: kind, reader: reader, withinBudget: withinBudget)
                }
                guard withinBudget() else { return result }
                let label = reader.rawLabel(container)
                result.append(Self(container: role, label: safe([label]) ? clip(label) : "",
                                   count: max(selected.count, items.count), items: items))
                break
            }
        }
        return result
    }

    private static func item<Node: Hashable>(_ entry: AXSelectedNodes<Node>.Entry, kind: String,
                                             reader: AXNodeReader<Node>, withinBudget: () -> Bool) -> Item {
        let position = entry.index.flatMap { $0 >= 0 && $0 < 1_000_000 ? $0 + 1 : nil }
        let withheld = Item(kind: kind, position: position, text: [], withheld: true)
        var stack = [entry.node]
        var seen: Set<Node> = []
        var texts: [String] = []
        while let node = stack.popLast(), seen.count < nodeLimit, texts.count < textLimit {
            guard withinBudget() else { return withheld }
            guard seen.insert(node).inserted else { continue }
            // Read the children first. That also bounds how long each node may take.
            let children = reader.children(node, nodeLimit).nodes
            let role = reader.role(node)
            let title = reader.text(node, kAXTitleAttribute), description = reader.text(node, kAXDescriptionAttribute)
            guard !AXTreeCrawler.isSecureField(role: role, subrole: reader.text(node, kAXSubroleAttribute),
                                               title: title, descriptionText: description) else { return withheld }
            let value = ["AXStaticText", "AXTextField"].contains(role) ? reader.text(node, kAXValueAttribute) : ""
            let raw = [value, title, description].first { !$0.isEmpty } ?? ""
            // Judge the whole text. A clipped secret can look harmless.
            guard safe([raw]) else { return withheld }
            let line = clip(raw)
            if !line.isEmpty, !texts.contains(line) { texts.append(line) }
            stack.append(contentsOf: children.reversed())
        }
        // A secret can be split across neighboring cells.
        guard safe(texts) else { return withheld }
        return Item(kind: kind, position: position, text: texts, withheld: false)
    }

    private static func safe(_ texts: [String]) -> Bool {
        texts.allSatisfy { WindowCaptureScope.allowsText($0) } && WindowCaptureScope.allowsObservationText(texts)
    }

    /// Whole characters only. The Brain counts code points and drops every
    /// selection if one text is too long, and a character can hold several.
    private static func clip(_ text: String) -> String {
        var line = String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(96))
        while line.unicodeScalars.count > scalarLimit { line.removeLast() }
        return line
    }
}
