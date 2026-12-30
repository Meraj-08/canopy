import ApplicationServices
import Foundation

extension PromptInjectionFilter {
    /// Snapshot and Guide verification must group the same displayed names.
    func axDisplayLabel(_ raw: String) -> String {
        // A dynamic label can change between traversal and this read.
        guard WindowCaptureScope.allowsText(raw, words: false) else { return "" }
        return String(redactSecrets(raw).redactedText.prefix(96))
    }
}

/// How a control that shares its label with others is told apart. The context
/// is untrusted text for the panel and the planner. It never lowers a risk.
public struct AXSameLabel: Codable, Sendable, Equatable {
    /// Place in reading order, from the top. Nil when the frames do not say.
    public let position: Int?
    public let count: Int
    /// The nearest name that belongs to this control and not to its twins.
    public let context: String?
    /// False means Canopy cannot tell it from another one, so it always asks.
    public let distinct: Bool
    public var acrossFrames: Bool?

    enum CodingKeys: String, CodingKey {
        case position, count, context, distinct
        case acrossFrames = "across_frames"
    }

    var place: String {
        let place = position.map { "Number \($0) of \(count) with this name, from the top" }
            ?? "One of \(count) with this name"
        return place + (context.map { ", in " + ActionConfirmation.quoted($0, limit: 80) } ?? "")
    }
}

/// How far up a control's parents are followed, itself included. Web pages nest
/// deeply. A control past this is never judged, so its window blocks input.
enum AXAncestry { static let limit = 64 }

/// Reads of one Accessibility tree. The executor passes live reads and the
/// fixtures pass a described window, so both run the same decisions.
struct AXNodeReader<Node: Hashable> {
    let text: (Node, String) -> String
    let frame: (Node) -> CGRect?
    let parent: (Node) -> Node?
    let children: (Node, Int) -> (nodes: [Node], status: AXScanStatus)
    /// The node takes typed text, whatever its role claims. True if unknown.
    let acceptsText: (Node) -> Bool
    /// Selected children under one attribute, up to a limit. Nil if unreadable.
    var selected: (Node, String, Int) -> AXSelectedNodes<Node>? = { _, _, _ in nil }

    func role(_ node: Node) -> String { text(node, kAXRoleAttribute) }

    func rawLabel(_ node: Node) -> String {
        let title = text(node, kAXTitleAttribute)
        return title.isEmpty ? text(node, kAXDescriptionAttribute) : title
    }
}

/// What a credential or privacy word on one node means for the window.
enum AXSensitivity: Equatable {
    case none
    /// Only a word on a control that takes no text. That control always asks.
    case word
    /// A secure field, or anything that cannot be shown to be harmless.
    case blocking

    /// Private browsing is recognized by these words, not by a secure field.
    private static let browsingWords = ["private", "incognito"]
    /// Controls that can carry such a word without being the protected content.
    private static let controls: Set<String> = AXTreeCrawler.interactiveRoles
        .subtracting(["AXTextField", "AXTextArea", "AXComboBox", "AXToolbar"])

    static func of(role: String, subrole: String, title: String, description: String,
                   bundle: String, acceptsText: () -> Bool) -> Self {
        let protected = AXTreeCrawler.isSecureField(role: role, subrole: subrole, title: title, descriptionText: description)
        let names = PromptInjectionFilter().normalize(title + " " + description)
        guard controls.contains(role) else { return protected ? .blocking : .none }
        guard protected || AXTreeCrawler.sensitiveRoleHints.contains(where: names.contains) else { return .none }
        guard title.utf8.count <= 8192, description.utf8.count <= 8192,
              !AXTreeCrawler.isSecureField(role: role, subrole: subrole, title: "", descriptionText: ""),
              !(ActionRisk.isBrowser(bundle) && browsingWords.contains(where: (title + " " + description).lowercased().contains)),
              !acceptsText() else { return .blocking }
        return .word
    }
}

/// One pass over an observed window: what blocks it, which controls it has
/// and which of them share a name.
struct AXWindowScan<Node: Hashable> {
    enum Finding {
        case blocked(Node)
        case human(Node)
        case other(Node)
        case control(Node)
    }

    struct Group: Equatable {
        struct Member: Equatable {
            let node: Node
            let role: String
            let frame: CGRect?
            let context: String?
            var areas: [Node] = []
        }

        /// Whether every control was seen. An unseen one could share the name.
        let complete: Bool
        /// In tree order, so a changed order is a changed group.
        let members: [Member]

        func place(of node: Node) -> AXSameLabel? {
            guard let member = members.first(where: { $0.node == node }), members.count > 1 else { return nil }
            let others = members.filter { $0.node != node }
            let frames = members.compactMap(\.frame).filter { !$0.isEmpty }
            let readable = frames.count == members.count &&
                !frames.indices.contains { index in frames[..<index].contains(frames[index]) }
            let position = member.frame.map { mine in
                1 + frames.filter { ($0.minY, $0.minX) < (mine.minY, mine.minX) }.count
            }
            func same(_ other: Member) -> Bool {
                guard other.role == member.role else { return false }
                guard let mine = member.context else { return true }
                return other.context.map(ActionRisk.normalized) == ActionRisk.normalized(mine)
            }
            let across = others.contains { $0.areas != member.areas }
            return AXSameLabel(position: readable ? position : nil, count: members.count,
                               context: across ? nil : member.context,
                               distinct: !across && complete && readable && !others.contains(where: same),
                               acrossFrames: across ? true : nil)
        }
    }

    /// How much of the window was judged. A node that could not be traced to the
    /// root was read but not judged, and it may be a password field.
    private(set) var status: AXScanStatus
    /// At least one node was read but could not be traced to the root.
    private(set) var hasUntraced = false
    /// In tree order, ending at a human check.
    private(set) var findings: [Finding] = []
    private(set) var controls: [Node] = []
    /// From each node up to the root, as read in this pass.
    private(set) var chains: [Node: [Node]] = [:]
    /// Tables, lists and outlines, which may hold a selection.
    private(set) var collections: [Node] = []
    /// Controls that carry a sensitive word but take no text.
    private(set) var worded: Set<Node> = []
    private var names: [String: [Node]] = [:]
    private(set) var groups: [String: Group] = [:]
    private(set) var privateWindow: DesktopObservation?
    private(set) var blocked = false
    private(set) var human = false

    /// `general` is false for sessions that keep the older, stricter policy.
    init(_ traversal: AXTraversal<Node>, root: Node?, bundle: String, general: Bool, reader: AXNodeReader<Node>,
         label: (Node) -> String, withinBudget: () -> Bool = { true }) {
        status = traversal.status
        guard let root else { return }
        var visible: [Node] = []
        for node in traversal.nodes {
            guard let chain = Self.path(node, through: root, known: chains, reader: reader) else { continue }
            chains[node] = chain
            visible.append(node)
        }
        hasUntraced = visible.count < traversal.nodes.count
        if status == .complete, hasUntraced { status = .truncated }
        for node in visible {
            let role = reader.role(node)
            let title = reader.text(node, kAXTitleAttribute), description = reader.text(node, kAXDescriptionAttribute)
            let subrole = reader.text(node, kAXSubroleAttribute)
            let sensitivity: AXSensitivity = general
                ? .of(role: role, subrole: subrole, title: title, description: description, bundle: bundle,
                      acceptsText: { reader.acceptsText(node) })
                : AXTreeCrawler.isSecureField(role: role, subrole: subrole, title: title, descriptionText: description)
                    ? .blocking : .none
            guard sensitivity != .blocking else {
                blocked = true
                if !human { findings.append(.blocked(node)) }
                continue
            }
            if !human, role == kAXStaticTextRole, AXControlPolicy.humanCheck(in: reader.text(node, kAXValueAttribute))
                || AXControlPolicy.humanCheck(in: label(node)) {
                human = true
                findings.append(.human(node))
            }
            if AXFormRank.collections.contains(role) { collections.append(node) }
            guard AXTreeCrawler.interactiveRoles.contains(role) || ["AXScrollArea", "AXScrollBar"].contains(role) else {
                if !human { findings.append(.other(node)) }
                continue
            }
            // The display name may end in the middle of a verification code.
            for raw in [title, description] where !raw.isEmpty {
                if !WindowCaptureScope.allowsText(raw, words: sensitivity != .word) {
                    blocked = true
                    privateWindow = DesktopObservation(bundleID: bundle, elements: [
                        AXElementSnapshot(ref: 1, role: "CanopyPrivateWindow", label: "",
                                          frame: [0, 0, 0, 0], enabled: false, secure: true)
                    ], scanStatus: AXScanStatus.unavailable.rawValue)
                }
            }
            controls.append(node)
            if sensitivity == .word { worded.insert(node) }
            let name = label(node)
            if !name.isEmpty { names[name, default: []].append(node) }
            if !human { findings.append(.control(node)) }
        }
        // Secrets and injected instructions in any name still block the window.
        if controls.contains(where: { !WindowCaptureScope.allowsText(label($0), words: !worded.contains($0)) }) {
            blocked = true
        }
        // Texts under each node, in tree order. Only same-named controls need them.
        var texts: [Node: [Node]] = [:]
        if general, names.contains(where: { $0.value.count > 1 }) {
            for text in visible where reader.role(text) == kAXStaticTextRole {
                for ancestor in chains[text] ?? [] { texts[ancestor, default: []].append(text) }
            }
        }
        for (name, nodes) in names where nodes.count > 1 {
            var holders: [Node: Int] = [:]
            for node in nodes { for ancestor in chains[node] ?? [] { holders[ancestor, default: 0] += 1 } }
            groups[name] = Group(complete: status == .complete, members: nodes.map { node in
                .init(node: node, role: reader.role(node), frame: reader.frame(node),
                      context: general && withinBudget()
                        ? Self.context(node, named: name, holders: holders, chains: chains, texts: texts, reader: reader) : nil,
                      areas: (chains[node] ?? []).filter { reader.role($0) == "AXWebArea" })
            })
        }
    }

    /// Rows and text may leave this scan only when every node in it was judged.
    var allowsScreenText: Bool { !hasUntraced && !blocked && !human }

    /// Why an answer cannot count for this window. The scan is taken again right
    /// before the question and right after it.
    func approvalRefusal(layer: AXScanStatus) -> TargetRefusal? {
        guard !blocked, !human else { return .protectedContent }
        return status(listing: controls.count, layer: layer) == .complete ? nil : .incompleteScan
    }

    /// The node's parents up to `root`. Nil if they are too many, repeat or end
    /// elsewhere. Paths already read in this pass are reused, so each parent is
    /// read once, which leaves time for the nodes themselves.
    private static func path(_ node: Node, through root: Node, known: [Node: [Node]],
                             reader: AXNodeReader<Node>) -> [Node]? {
        var current: Node? = node
        var chain: [Node] = []
        while let next = current, chain.count < AXAncestry.limit, !chain.contains(next) {
            if let rest = known[next] {
                guard chain.count + rest.count <= AXAncestry.limit, !rest.contains(where: chain.contains) else { return nil }
                return chain + rest
            }
            chain.append(next)
            if next == root { return chain }
            current = reader.parent(next)
        }
        return nil
    }

    /// The status to report when `listed` controls are sent. Input needs `complete`.
    func status(listing listed: Int, layer: AXScanStatus) -> AXScanStatus {
        guard layer == .complete else { return layer }
        return status == .complete && listed < controls.count ? .truncated : status
    }

    /// What is selected in the window's tables and lists, under the same rule as
    /// rows and text. Nothing is reported if any node went unjudged.
    func selections(reader: AXNodeReader<Node>, withinBudget: () -> Bool) -> [AXSelection] {
        guard allowsScreenText, privateWindow == nil else { return [] }
        return AXSelection.read(in: collections, reader: reader, withinBudget: withinBudget)
    }

    /// Read the window again, for the check right before a press.
    static func again(_ root: Node, bundle: String, limit: Int, reader: AXNodeReader<Node>, label: (Node) -> String,
                      withinBudget: () -> Bool = { true }) -> Self {
        let nodes = AXTraversal.scan([root], limit: limit, withinBudget: withinBudget, children: reader.children)
        return Self(nodes, root: root, bundle: bundle, general: true, reader: reader, label: label, withinBudget: withinBudget)
    }

    func keepsGuide(_ handle: Node, named name: String, group: Group?) -> Bool {
        !name.isEmpty && !blocked && !human && status == .complete
            && names[name]?.contains(handle) == true && groups[name] == group
    }

    /// The same controls carry this name, in the same order, places and surroundings.
    func keeps(_ group: Group, named name: String) -> Bool {
        !blocked && !human && groups[name] == group
    }

    /// The nearest usable name on a row, section or form that holds this
    /// control and none of the others that share its label.
    private static func context(_ node: Node, named name: String, holders: [Node: Int], chains: [Node: [Node]],
                                texts: [Node: [Node]], reader: AXNodeReader<Node>) -> String? {
        func usable(_ text: String) -> String? {
            let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !line.isEmpty, line.count <= 512, ActionRisk.normalized(line) != ActionRisk.normalized(name),
                  !ActionRisk.words(line).isEmpty, !ActionRisk.disguised(line), !AXControlPolicy.humanCheck(in: line),
                  WindowCaptureScope.allowsText(line) else { return nil }
            return line.prefix(80, scalars: AXScreenReadingLimits.contextScalars)
        }
        for ancestor in (chains[node] ?? []).dropFirst() {
            guard holders[ancestor] == 1 else { return nil }
            if let title = usable(reader.rawLabel(ancestor)) { return title }
            for text in texts[ancestor] ?? [] where chains[text]?.contains(node) != true {
                let value = reader.text(text, kAXValueAttribute)
                if let found = usable(value.isEmpty ? reader.rawLabel(text) : value) { return found }
            }
        }
        return nil
    }
}
