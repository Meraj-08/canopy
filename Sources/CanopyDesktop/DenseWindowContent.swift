import Foundation
import CanopyBrainClient

extension WindowReader {
    enum Section: String, CaseIterable {
        case selection = "Selection", headings = "Headings", headers = "Headers"
        case body = "Body", page = "Other page text", events = "Events", entries = "Entries", rows = "Rows", links = "Links"
    }

    struct Profile {
        let app: MacApp
        var bytes: Int { browser ? 24_576 : 16_384 }
        var nodes: Int { browser ? 2_048 : 1_536 }
        var browser: Bool { app == .safari || app == .chrome }

        private static let containers: Set<String> = [
            "AXGroup", "AXSplitGroup", "AXScrollArea", "AXTabGroup", "AXList", "AXOutline",
            "AXTable", "AXGrid", "AXRow", "AXCell", "AXColumn", "AXBrowser", "AXLayoutArea",
            "AXLayoutItem", "AXWebArea", "AXLandmarkMain", "AXLandmarkRegion", "AXLandmarkNavigation",
            "AXLandmarkComplementary", "AXLandmarkBanner", "AXLandmarkContentInfo", "AXArticle",
            "AXSection", "AXParagraph", "AXGenericContainer", "AXDescriptionList", "AXListItem", "AXHeading", "AXLink"
        ]

        func descends(_ role: String) -> Bool { Self.containers.contains(role) }

        func section(role: String, ancestors: [String], selected: Bool) -> Section? {
            let web = ancestors.contains("AXWebArea")
            let list = ancestors.contains { ["AXTable", "AXGrid", "AXList", "AXOutline", "AXBrowser",
                                             "AXLayoutArea"].contains($0) }
            let row = role == "AXRow" || ancestors.contains("AXRow")
            let text = role == "AXStaticText"
            let field = role == "AXTextArea"
            let scroll = ancestors.contains("AXScrollArea")
            if browser {
                guard web else { return nil }
                if role == "AXHeading" { return .headings }
                if role == "AXLink" { return .links }
                if text {
                    if ancestors.contains("AXLink") { return .links }
                    if ancestors.contains("AXHeading") { return .headings }
                    if row { return .rows }
                    return ancestors.contains { ["AXLandmarkNavigation", "AXLandmarkComplementary",
                                                  "AXLandmarkBanner", "AXLandmarkContentInfo"].contains($0) }
                        ? .page : .body
                }
                if role == "AXCell" { return .rows }
                return nil
            }
            switch app {
            case .finder:
                guard list || scroll else { return nil }
                return ["AXRow", "AXCell", "AXStaticText", "AXImage", "AXLayoutItem"].contains(role)
                    ? (selected ? .selection : .entries) : nil
            case .mail, .notes:
                if field && scroll && !list { return .body }
                if role == "AXHeading" || role == "AXHeader" { return .headers }
                if web && !list && (text || role == "AXLink") { return .body }
                if list && (role == "AXRow" || role == "AXCell" || text || role == "AXLayoutItem") {
                    return selected ? .selection : .entries
                }
                if text && scroll { return app == .mail ? .headers : .body }
            case .calendar:
                if ["AXButton", "AXStaticText", "AXLayoutItem", "AXCell", "AXRow"].contains(role),
                   list || scroll { return selected ? .selection : .events }
            case .numbers, .excel:
                if list && ["AXCell", "AXRow", "AXStaticText", "AXHeader"].contains(role) {
                    if selected { return .selection }
                    return role == "AXHeader" ? .headers : .rows
                }
            default: break
            }
            return nil
        }
    }

    struct Fragment {
        let section: Section
        let text: String
        var row: Int? = nil
        var rowLabel = false
    }

    // Preserve encounter order within each section. Reserve space across sections
    // before rendering so a long body or listing cannot bury other evidence.
    static func render(_ fragments: [Fragment], budget: Int) throws -> String {
        let raw = fragments.map(\.text).joined(separator: "\n")
        guard !raw.isEmpty else { throw Failure.unavailable }
        guard ScreenSecrets.area(raw, online: true) != nil, !RequestSecrets.blocks(raw) else {
            throw Failure.unsafe
        }
        let groups = Dictionary(grouping: fragments, by: \.section).mapValues { group in
            var lines: [[String]] = []
            var lineForRow: [Int: Int] = [:]
            var rowLabels: [Int: String] = [:]
            var seen: Set<String> = []
            for fragment in group {
                if let row = fragment.row {
                    let cell = fragment.text.split(whereSeparator: \.isNewline).joined(separator: " ")
                    if lineForRow[row] == nil {
                        lineForRow[row] = lines.count
                        lines.append([])
                    }
                    if fragment.rowLabel {
                        rowLabels[row] = cell
                    } else if let line = lineForRow[row] {
                        lines[line].append(cell)
                    }
                } else if seen.insert(fragment.text).inserted {
                    lines.append([fragment.text])
                }
            }
            for (row, line) in lineForRow where lines[line].isEmpty {
                if let label = rowLabels[row] { lines[line].append(label) }
            }
            return lines.map { $0.joined(separator: " | ") }
        }
        let sizes = groups.mapValues { $0.reduce(0) { $0 + $1.utf8.count + 1 } }
        let sections = Section.allCases.filter { groups[$0] != nil }
        let headingBytes = sections.reduce(0) { $0 + $1.rawValue.utf8.count + 4 }
        var remaining = budget - headingBytes
        guard remaining > 0 else { throw Failure.unavailable }
        var allowances: [Section: Int] = [:]
        for (index, section) in sections.sorted(by: {
            sizes[$0, default: 0] < sizes[$1, default: 0]
        }).enumerated() {
            let needed = sizes[section, default: 0]
            let allowance = min(needed, remaining / (sections.count - index))
            allowances[section] = allowance
            remaining -= allowance
        }
        return sections.compactMap { section -> String? in
            var left = allowances[section, default: 0]
            var lines: [String] = []
            for text in groups[section, default: []] {
                if text.utf8.count < left {
                    lines.append(text)
                    left -= text.utf8.count + 1
                } else if lines.isEmpty, left > 1 {
                    // The full fragment was inspected before taking this prefix.
                    var prefix = ""
                    for scalar in text.unicodeScalars {
                        guard scalar.utf8.count < left else { break }
                        prefix.unicodeScalars.append(scalar)
                        left -= scalar.utf8.count
                    }
                    if !prefix.isEmpty { lines.append(prefix) }
                    break
                }
            }
            return lines.isEmpty ? nil : "[\(section.rawValue)]\n" + lines.joined(separator: "\n")
        }.joined(separator: "\n\n")
    }

    static func publicLink(_ url: URL) -> String? {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""), parts.host != nil,
              parts.user == nil, parts.password == nil else { return nil }
        parts.query = nil
        parts.fragment = nil
        // Paths can be signed or carry reset credentials.
        parts.path = ""
        return parts.string
    }
}
