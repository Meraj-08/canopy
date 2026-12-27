import Foundation

/// A complete list and the current note in one folder. Duplicate checkbox labels
/// are rejected when building this snapshot.
struct NoteState: Equatable {
    var folder: String
    var titles: [String]
    var selected: String
    var text: String
    var range: NSRange
    var items: [String: Bool]
    var locked = false
    var shared = false
    var style: EverydayIntent?
    struct Font: Equatable {
        let name: String
        let size: Double
        var bold: Bool { name.lowercased().contains("bold") }
    }
    var fonts: [Font] = []

    func allows(_ intent: EverydayIntent) -> Bool {
        guard !locked, !folder.isEmpty, !ActionRisk.disguised(folder), !ActionRisk.disguised(selected) else { return false }
        if intent == .newNote { return !titles.contains("") && Set(titles).count == titles.count }
        if case .open(let title) = intent {
            return !ActionRisk.disguised(title) && title != selected && titles.filter { $0 == title }.count == 1
        }
        guard titles.filter({ $0 == selected }).count == 1,
              text.components(separatedBy: "\n").first == selected,
              let r = Range(range, in: text) else { return false }
        func wholeParagraph() -> Bool {
            guard !r.isEmpty else { return false }
            var start = 0, end = 0
            (text as NSString).getParagraphStart(&start, end: nil, contentsEnd: &end,
                                                 for: NSRange(location: range.location, length: 0))
            return range.location == start && NSMaxRange(range) == end
        }
        func distinctTitle(_ result: String) -> Bool {
            let title = result.components(separatedBy: "\n")[0]
            return title == selected || !titles.contains(title)
        }
        switch intent {
        case .append(let value): return !value.isEmpty && distinctTitle(text + value)
        case .insert(let value):
            return !value.isEmpty && r.isEmpty && (text.isEmpty || range.location > selected.utf16.count) &&
                distinctTitle(text.replacingCharacters(in: r, with: value))
        case .heading, .bold:
            return !r.isEmpty && (intent != .heading || wholeParagraph()) && style != intent && !fonts.isEmpty &&
                (intent != .bold || fonts.allSatisfy { !$0.bold })
        case .checklist: return wholeParagraph() && items[String(text[r])] == nil
        case .tick(let title): return !ActionRisk.disguised(title) && items[title] == false
        default: return false
        }
    }

    func proves(_ intent: EverydayIntent, _ after: Self) -> Bool {
        guard allows(intent), folder == after.folder, !after.locked else { return false }
        if intent == .newNote {
            return after.selected.isEmpty && after.text.isEmpty && after.titles.sorted() == (titles + [""]).sorted()
        }
        if case .open(let title) = intent {
            return after.selected == title && after.text.components(separatedBy: "\n").first == title &&
                titles.sorted() == after.titles.sorted()
        }
        guard shared == after.shared else { return false }
        // The editor's first line is also the title shown in the list.
        let title = after.text.components(separatedBy: "\n")[0]
        let expected = titles.map { $0 == selected ? title : $0 }
        guard after.selected == title, after.titles.sorted() == expected.sorted() else { return false }
        switch intent {
        case .append(let value): return after.text.utf8.elementsEqual((text + value).utf8)
        case .insert(let value):
            guard let r = Range(range, in: text) else { return false }
            return after.text.utf8.elementsEqual(text.replacingCharacters(in: r, with: value).utf8)
        case .heading, .bold:
            guard after.text == text, after.range == range, after.style == intent,
                  !after.fonts.isEmpty, fonts != after.fonts else { return false }
            return intent == .heading || after.fonts.allSatisfy(\.bold)
        case .checklist:
            guard let r = Range(range, in: text) else { return false }
            return after.text == text && after.items[String(text[r])] == false
        case .tick(let title): return after.text == text && after.items[title] == true
        default: return false
        }
    }
}

/// Inspect only the selected folder, current note and requested row. A lock or
/// sharing badge can be several cells below a row in the native outline.
struct NoteIndicators {
    let locked, shared: Bool

    static func read<Node: Hashable>(nodes: [Node], rows: [Node], window: Node,
                                     parent: (Node) -> Node?, metadata: (Node) -> String) -> Self? {
        let relevant = Set(rows)
        guard !relevant.isEmpty, relevant.isSubset(of: Set(nodes)) else { return nil }
        var flags: [String] = []
        for child in nodes where child != window {
            var node = child
            for _ in 0..<16 {
                if relevant.contains(node) {
                    flags.append(metadata(child).lowercased())
                    break
                }
                guard let ancestor = parent(node), ancestor != window else { break }
                node = ancestor
            }
        }
        let text = flags.joined(separator: " ")
        let words = Set(ActionRisk.words(text))
        let locked = !words.isDisjoint(with: ["lock", "locked", "protected", "padlock", "लॉक"]) ||
            text.contains("lockednote") || text.contains("notelocked")
        return Self(locked: locked, shared: text.contains("shared") || text.contains("साझा"))
    }
}

struct NoteSelectionGuard<Node: Equatable> {
    struct Snapshot: Equatable {
        let editor, row: Node
        let range: NSRange
    }
    let approved: Snapshot
    let end: NSRange
    let read: () -> Snapshot?

    static func precommit(_ intent: EverydayIntent, gate: Self?, atEnd: Bool,
                          hold: () -> DesktopResult?) -> DesktopResult? {
        if let refusal = hold() { return refusal }
        switch intent {
        case .bold, .heading, .checklist, .insert, .append:
            guard let gate, let live = gate.read(), live.editor == gate.approved.editor,
                  live.row == gate.approved.row, live.range == (atEnd ? gate.end : gate.approved.range)
            else { return .refused("Check the note and selection before continuing.") }
            return nil
        default: return nil
        }
    }
}
