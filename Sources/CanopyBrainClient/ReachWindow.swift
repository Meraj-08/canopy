import ApplicationServices
import Foundation

enum ReachRecipient: Equatable {
    case local, online(String)

    func allowed(approvedOnlineRecipient: String?) -> Bool {
        switch self {
        case .local: true
        case .online(let name):
            !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && name == approvedOnlineRecipient
        }
    }
}

struct ReachNode<ID: Hashable> {
    let role: String
    var children: [ID] = []
    var title = "", detail = "", subrole = "", identifier = "", placeholder = ""
    var frame: CGRect?
    var focused = false, hidden = false, modal = false, editable = false
    var staticText = ""

    var name: String { title.isEmpty ? detail : title }
    var editor: Bool { editable || ["AXTextField", "AXTextArea", "AXComboBox"].contains(role) }
    var layer: Bool {
        modal || ["AXMenu", "AXSheet", "AXPopover", "AXDialog"].contains(role)
            || ["AXDialog", "AXSystemDialog", "AXApplicationDialog", "AXApplicationAlertDialog",
                "AXApplicationAlert"].contains(subrole)
    }
}

enum ReachScan<ID: Hashable> {
    case unfinished, blocked, human
    case complete(ReachWindow<ID>)
}

/// Local only. Only a complete pass can produce planner data or an action candidate.
struct ReachWindow<ID: Hashable> {
    typealias Node = ReachNode<ID>
    let root: ID
    let bundle: String
    let started: ContinuousClock.Instant
    private let now: () -> ContinuousClock.Instant
    private(set) var order: [ID] = []
    private(set) var nodes: [ID: Node] = [:]
    private(set) var parent: [ID: ID] = [:]
    private(set) var visible: Set<ID> = []
    private(set) var layers: [ID] = []
    private(set) var worded: Set<ID> = []
    private(set) var labels: [ID: String] = [:]
    private(set) var groups: [String: [ID]] = [:]
    private var focusedAreas: Set<ID> = []
    private var focused: Set<ID> = []

    var fresh: Bool { !Task.isCancelled && now() < started + .seconds(2) }

    func path(_ id: ID) -> [ID] {
        Array(sequence(first: id) { parent[$0] })
    }

    static func scan(root: ID, bundle: String, now: @escaping () -> ContinuousClock.Instant = { .now },
                     cancelled: () -> Bool = { false },
                     acceptsText: (ID) -> Bool = { _ in true }, read: (ID) -> Node?) -> ReachScan<ID> {
        guard !ActionRisk.protected(bundle) else { return .blocked }
        var result = Self(root: root, bundle: bundle, started: now(), now: now)
        let deadline = result.started + .milliseconds(1500)
        func running() -> Bool { !Task.isCancelled && !cancelled() && now() < deadline }
        var stack = [root], seen: Set<ID> = [root]
        var checked = Set<String>()
        while let id = stack.popLast() {
            guard running(), let node = read(id), running(), !node.role.isEmpty,
                  id != root || node.role == "AXWindow",
                  !node.children.isEmpty || !["AXWindow", "AXWebArea"].contains(node.role),
                  node.children.count <= 5000 - seen.count, result.path(id).count <= 128,
                  node.staticText.utf8.count <= 65536 else { return .unfinished }
            for child in node.children.reversed() {
                // Multiple parents would make visibility and editable ancestry ambiguous.
                guard seen.insert(child).inserted else { return .unfinished }
                result.parent[child] = id
                stack.append(child)
            }
            result.order.append(id)
            result.nodes[id] = node
            if node.layer { result.layers.append(id) }
            if node.focused {
                result.focused.insert(id)
                if let area = result.parent[id], area != root { result.focusedAreas.insert(area) }
            }
            if !node.hidden, let frame = node.frame, !frame.isEmpty,
               result.path(id).allSatisfy({ ancestor in
                   guard let item = result.nodes[ancestor], !item.hidden else { return false }
                   if ["AXWindow", "AXScrollArea", "AXWebArea"].contains(item.role) {
                       return item.frame?.contains(frame) == true
                   }
                   return true
               }) { result.visible.insert(id) }

            let sensitivity = AXSensitivity.of(role: node.role, subrole: node.subrole, title: node.title,
                description: node.detail, bundle: bundle, acceptsText: { node.editable || acceptsText(id) })
            if sensitivity == .blocking || AXTreeCrawler.isSecureField(role: node.editor ? "AXTextField" : node.role,
                subrole: node.subrole, title: node.editor ? node.title : "", descriptionText: node.editor ? node.detail : "",
                identifier: node.identifier, placeholder: node.placeholder) { return .blocked }
            if sensitivity == .word { result.worded.insert(id) }
            for var text in [node.title, node.detail, node.staticText] where !text.isEmpty {
                while true {
                    if AXControlPolicy.humanCheck(in: text) { return .human }
                    guard text.count > 1024 else { break }
                    text.removeFirst(944)
                    guard running() else { return .unfinished }
                }
            }
            if AXTreeCrawler.interactiveRoles.contains(node.role) || ["AXScrollArea", "AXScrollBar"].contains(node.role) {
                if checked.insert((sensitivity == .word ? "w" : "c") + node.name).inserted,
                   !WindowCaptureScope.allowsText(node.name, words: sensitivity != .word) { return .blocked }
                result.add(id, label: String(node.name.prefix(96)))
            }
        }
        guard running() else { return .unfinished }
        let rows = result.rowNames(running: running)
        for id in result.order {
            if let name = rows[id] {
                if result.visible.contains(id) { result.add(id, label: name) }
                else { result.groups[name, default: []].append(id) }
            }
        }
        return running() ? .complete(result) : .unfinished
    }

    private mutating func add(_ id: ID, label: String) {
        labels[id] = label
        groups[label, default: []].append(id)
    }

    func planner(for recipient: ReachRecipient, approvedOnlineRecipient: String? = nil,
                 goal: String = "", find: String = "") -> (controls: [ID], omitted: Int)? {
        guard fresh, recipient.allowed(approvedOnlineRecipient: approvedOnlineRecipient) else { return nil }
        let words = goal.lowercased().split(whereSeparator: \.isWhitespace).prefix(32)
        var buckets = Array(repeating: [ID](), count: 32)
        for id in order {
            guard let label = labels[id], find.isEmpty || label.localizedCaseInsensitiveContains(find) else { continue }
            let chain = path(id)
            var score = chain.contains(where: { nodes[$0]?.layer == true }) ? 16 : 0
            if focused.contains(id) { score += 8 }
            if chain.contains(where: focusedAreas.contains) { score += 4 }
            if visible.contains(id) { score += 2 }
            if words.contains(where: { label.localizedCaseInsensitiveContains(String($0)) }) { score += 1 }
            buckets[score].append(id)
        }
        let controls = Array(buckets.reversed().joined().prefix(160))
        return fresh ? (controls, labels.count - controls.count) : nil
    }
}
