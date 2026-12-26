import ApplicationServices
import Foundation

/// How much of the visible text the Mac could read. Travels with the text, so a
/// missing line is never taken as proof that something is not on screen.
public struct ScreenReading: Sendable, Equatable {
    public enum Status: String, Sendable { case complete, partial, withheld, off }

    public let status: Status
    /// Visible lines from the top, already checked for codes and secrets.
    public let lines: [String]
    /// Rows that exist but were not read, such as the rest of a long list.
    public let moreRows: Int

    static let off = Self(status: .off, lines: [], moreRows: 0)

    var wire: [String: Any] {
        ["status": status.rawValue, "lines": lines, "more_rows": moreRows]
    }
}

enum AXScreenReadingLimits {
    /// Controls and rows sent to the helper on this Mac. It picks the few a model
    /// sees. Must match MAX_ELEMENTS in screen_reading.py. Controls keep their own limit.
    static let listed = 400
    /// Extra elements read for the rows in view when the scan had no room for them.
    static let beyondScan = 400

    /// The longest texts the helper accepts, in code points. One character can hold many.
    /// It drops the whole reading for one long line, and cuts or drops the others.
    static let lineScalars = 1000
    static let detailScalars = 400
    static let contextScalars = 160
}

extension StringProtocol {
    /// Whole characters only, within both limits.
    func prefix(_ characters: Int, scalars: Int) -> String {
        var end = startIndex, room = scalars
        for index in indices.prefix(characters) {
            room -= self[index].unicodeScalars.count
            guard room >= 0 else { break }
            end = self.index(after: index)
        }
        return String(self[..<end])
    }
}

/// Rows of native lists and the text around them, from one finished scan.
/// Field contents are never read here: the user may be typing in them.
struct AXScreenReading<Node: Hashable> {
    struct Row {
        let node: Node
        /// The row's own title, or the first text in it.
        let name: String
        /// Its other texts, such as a date or a sender.
        let detail: String
        let frame: CGRect?
        let selected: Bool
        /// The name as it is listed. Long names can become equal here.
        var label: String { String(name.prefix(96)) }
    }

    /// Rows that share a listed name. Takes every row found, because one that is
    /// not listed can still be the row the user meant.
    static func twins(_ rows: [Row], complete: Bool) -> [String: AXWindowScan<Node>.Group] {
        Dictionary(grouping: rows, by: \.label).filter { $0.value.count > 1 }.mapValues { same in
            .init(complete: complete, members: same.map {
                .init(node: $0.node, role: kAXRowRole, frame: $0.frame, context: $0.detail.isEmpty ? nil : $0.detail.prefix(80, scalars: AXScreenReadingLimits.contextScalars))
            })
        }
    }

    private struct Place { var row: Node?; var web = false; var clip: CGRect? }

    static var lineLimit: Int { 400 }
    static var textLimit: Int { 16_384 }
    private static var rowParts: Int { 64 }

    private(set) var rows: [Row] = []
    private(set) var reading = ScreenReading.off

    /// `nodes` are in scan order, so an element always follows its parent.
    init(_ nodes: [Node], complete: Bool, root: Node, reader: AXNodeReader<Node>, focused: Node? = nil,
         unreadRows: Int = 0, selectedRows: (Node) -> [Node], withinBudget: () -> Bool = { true }) {
        var places: [Node: Place] = [:], parts: [Node: [Node]] = [:], order: [Node] = []
        var texts: [(node: Node, clip: CGRect?)] = []
        var partial = !complete, unread = unreadRows
        for node in nodes {
            guard withinBudget() else { partial = true; break }
            let role = reader.role(node)
            var place = node == root ? Place() : reader.parent(node).flatMap { places[$0] } ?? Place()
            if role == "AXWebArea" { place.web = true }
            if role == kAXRowRole, !place.web, place.row == nil {
                place.row = node
                order.append(node)
            }
            if ["AXWindow", "AXSheet", "AXScrollArea", "AXWebArea"].contains(role), let frame = reader.frame(node), !frame.isEmpty {
                place.clip = place.clip.map { $0.intersection(frame) } ?? frame
            }
            places[node] = place
            if let row = place.row {
                parts[row, default: []].append(node)
            } else if role == kAXStaticTextRole {
                texts.append((node, place.clip))
            } else if role == kAXTextAreaRole {
                partial = true // The document itself stays unread.
            }
        }

        var chosen: [Node: Bool] = [:]
        var found: [Row] = []
        for row in order {
            guard withinBudget() else { partial = true; unread += order.count - found.count; break }
            let parts = (parts[row] ?? []).prefix(Self.rowParts)
            guard let (name, detail) = Self.describe(Array(parts), row: row, focused: focused, reader: reader) else {
                partial = true
                unread += 1
                continue
            }
            if chosen[row] == nil, let list = reader.parent(row) {
                let selected = Set(selectedRows(list))
                for sibling in order where reader.parent(sibling) == list { chosen[sibling] = selected.contains(sibling) }
            }
            found.append(Row(node: row, name: name, detail: detail, frame: reader.frame(row), selected: chosen[row] ?? false))
        }

        var lines: [String] = [], size = 0
        reading: for (node, clip) in texts {
            guard withinBudget() else { partial = true; break }
            guard let frame = reader.frame(node), !frame.isEmpty else { partial = true; continue }
            if let clip, !clip.intersects(frame) { continue }
            let value = reader.text(node, kAXValueAttribute)
            for line in Self.lines(value.isEmpty ? reader.rawLabel(node) : value) {
                guard lines.count < Self.lineLimit, size + line.utf8.count <= Self.textLimit else { partial = true; break reading }
                lines.append(line)
                size += line.utf8.count + 1
            }
        }

        // One rule for every recipient, because a backup can be another company.
        func safe(_ rows: [Row], _ lines: [String]) -> Bool {
            let all = rows.map { $0.detail.isEmpty ? $0.name : $0.name + " " + $0.detail } + lines
            return all.isEmpty || ScreenSecrets.area(all.joined(separator: "\n"), online: true) != nil
        }
        var status = partial ? ScreenReading.Status.partial : .complete
        if !safe(found, lines) {
            status = .withheld
            lines = []
            if !safe(found, []) {
                unread += found.count
                found = []
            }
        }
        rows = found
        reading = ScreenReading(status: status, lines: lines, moreRows: unread)
    }

    struct Beyond {
        /// In scan order, each after its parent.
        var nodes: [Node] = []
        /// Rows neither the scan nor this look has seen.
        var unread = 0
        /// A protected field sits in one of these rows.
        var protected = false
    }

    /// Rows in view that a full scan had no room for, for their names only. The
    /// scan stays incomplete, so none of them can be selected.
    static func beyond(_ nodes: [Node], reader: AXNodeReader<Node>, visibleRows: (Node) -> [Node]?,
                       rowCount: (Node) -> Int?, withinBudget: () -> Bool) -> Beyond {
        var result = Beyond(), seen = Set(nodes)
        let roles = Dictionary(uniqueKeysWithValues: nodes.map { ($0, reader.role($0)) })
        func inPage(_ node: Node) -> Bool {
            var next = reader.parent(node), steps = 0
            while let node = next, steps < 24 {
                let role = roles[node] ?? reader.role(node)
                if role == "AXWebArea" { return true }
                if role == kAXWindowRole { return false }
                next = reader.parent(node)
                steps += 1
            }
            return true // Not shown to be native.
        }
        for list in nodes where [kAXTableRole, kAXOutlineRole].contains(roles[list] ?? "") {
            guard withinBudget() else { break }
            guard !inPage(list) else { continue }
            for row in visibleRows(list) ?? [] where reader.role(row) == kAXRowRole && reader.parent(row) == list {
                let room = AXScreenReadingLimits.beyondScan - result.nodes.count
                guard withinBudget(), room > 0 else { break }
                let branch = AXTraversal.scan([row], limit: min(rowParts, room), withinBudget: withinBudget, children: reader.children)
                for node in branch.nodes {
                    if AXTreeCrawler.isSecureField(role: reader.role(node), subrole: reader.text(node, kAXSubroleAttribute),
                                                   title: reader.text(node, kAXTitleAttribute),
                                                   descriptionText: reader.text(node, kAXDescriptionAttribute)) { result.protected = true }
                    if seen.insert(node).inserted { result.nodes.append(node) }
                }
            }
            let known = nodes.filter { roles[$0] == kAXRowRole && reader.parent($0) == list }.count
                + result.nodes.filter { reader.role($0) == kAXRowRole && reader.parent($0) == list }.count
            result.unread += max(0, (rowCount(list) ?? 0) - known)
        }
        return result
    }

    /// The name of one row right now, by the same rules as the scan.
    static func name(of row: Node, focused: Node? = nil, reader: AXNodeReader<Node>) -> String? {
        let scan = AXTraversal.scan([row], limit: rowParts, withinBudget: { true }, children: reader.children)
        guard scan.status != .unavailable else { return nil }
        return describe(scan.nodes, row: row, focused: focused, reader: reader)?.name
    }

    private static func describe(_ parts: [Node], row: Node, focused: Node?,
                                 reader: AXNodeReader<Node>) -> (name: String, detail: String)? {
        var texts: [String] = []
        let title = clean(reader.rawLabel(row))
        if !title.isEmpty { texts.append(title) }
        for part in parts where part != row && part != focused {
            let role = reader.role(part)
            // Finder and other lists show a file name in a field that is not being edited.
            guard role == kAXStaticTextRole || role == kAXTextFieldRole,
                  !AXTreeCrawler.isSecureField(role: role, subrole: reader.text(part, kAXSubroleAttribute),
                                               title: reader.text(part, kAXTitleAttribute),
                                               descriptionText: reader.text(part, kAXDescriptionAttribute)) else { continue }
            let value = clean(reader.text(part, kAXValueAttribute))
            if !value.isEmpty, !texts.contains(value) { texts.append(value) }
            if texts.count > 6 { break }
        }
        guard let name = texts.first else { return nil }
        return (name, clip(texts.dropFirst().joined(separator: " · "), 160, scalars: AXScreenReadingLimits.detailScalars))
    }

    private static func clean(_ text: String) -> String {
        text.prefix(2048).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func lines(_ text: String) -> [String] {
        text.prefix(textLimit).split(whereSeparator: \.isNewline).map { clip(clean(String($0)), 400, scalars: AXScreenReadingLimits.lineScalars) }.filter { !$0.isEmpty }
    }

    private static func clip(_ text: String, _ limit: Int, scalars: Int) -> String {
        text.count > limit || text.unicodeScalars.count > scalars
            ? text.prefix(limit - 1, scalars: scalars - 1) + "…" : text
    }
}
