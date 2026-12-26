import ApplicationServices
import Testing
@testable import CanopyBrainClient

/// Dense described windows. No Accessibility calls.
@MainActor
struct FormTraversalTests {
    private struct Tree {
        var roles: [Int: String] = [0: "AXWindow"]
        var children: [Int: [Int]] = [:]

        mutating func add(_ role: String, to parent: Int = 0) -> Int {
            let id = roles.count
            roles[id] = role
            children[parent, default: []].append(id)
            return id
        }

        func read(_ node: Int, _ limit: Int) -> (nodes: [Int], status: AXScanStatus) {
            let all = children[node] ?? []
            return (Array(all.prefix(max(0, limit))), all.count > limit ? .truncated : .complete)
        }

        func usual(_ limit: Int = 400) -> AXTraversal<Int> {
            AXTraversal.scan([0], limit: limit, withinBudget: { true }, children: read)
        }

        func forms(_ limit: Int = 400, discovery: () -> Bool = { true }) -> AXTraversal<Int> {
            AXTraversal.scanForForms(0, limit: limit, withinBudget: { true }, withinDiscovery: discovery,
                                     role: { roles[$0]! }, children: read)
        }
    }

    private static let formRoles = ["AXTextField", "AXTextArea", "AXComboBox", "AXCheckBox", "AXRadioButton",
                                    "AXPopUpButton", "AXButton", "AXTable", "AXList"]

    /// A long table first, then a form nested several groups deep.
    private func dense(rows: Int = 900) -> (tree: Tree, form: [Int]) {
        var tree = Tree()
        let table = tree.add("AXTable")
        let page = tree.add("AXGroup")
        for _ in 0..<rows {
            let row = tree.add("AXRow", to: table)
            for _ in 0..<4 { _ = tree.add("AXStaticText", to: tree.add("AXCell", to: row)) }
        }
        var group = page
        for _ in 0..<8 { group = tree.add("AXGroup", to: group) }
        let form = Self.formRoles.map { role in tree.add(role, to: group) }
        return (tree, form)
    }

    @Test func aFormBehindALongTableIsFound() {
        let (tree, form) = dense()
        #expect(!tree.usual().nodes.contains(where: form.contains))
        let found = tree.forms()
        #expect(form.filter { !found.nodes.contains($0) }.map { tree.roles[$0]! } == [])
        // Finding them does not make the window complete, so input stays blocked.
        #expect(found.status == .truncated)
        #expect(!DesktopActionExecutor.scanAllows("ax_press", scan: found.status, layer: .complete, general: true))
    }

    @Test func nothingTheUsualScanReadsIsDropped() {
        let (tree, _) = dense()
        let usual = tree.usual(), found = tree.forms()
        #expect(Array(found.nodes.prefix(usual.nodes.count)) == usual.nodes)
        #expect(Set(found.nodes).count == found.nodes.count && found.nodes.count <= 400 + 160)
    }

    @Test func aWindowWithinTheLimitIsUnchangedAndCostsNoExtraReads() {
        let (tree, _) = dense(rows: 20)
        var roleReads = 0
        let found = AXTraversal.scanForForms(0, limit: 400, withinBudget: { true }, withinDiscovery: { true },
                                             role: { roleReads += 1; return tree.roles[$0]! }, children: tree.read)
        #expect(found.nodes == tree.usual().nodes && found.status == .complete && roleReads == 0)
    }

    @Test func fieldsComeBeforeButtonsWhenThereAreTooMany() {
        var tree = Tree()
        let first = tree.add("AXGroup"), second = tree.add("AXGroup")
        for _ in 0..<400 { _ = tree.add("AXStaticText") }
        for _ in 0..<300 { _ = tree.add("AXButton", to: first) }
        let fields = (0..<40).map { _ in tree.add("AXTextField", to: second) }
        #expect(fields.allSatisfy(tree.forms().nodes.contains))
    }

    @Test func runningOutOfDiscoveryTimeKeepsTheUsualScan() {
        let (tree, _) = dense()
        let found = tree.forms(discovery: { false })
        #expect(found.nodes == tree.usual().nodes && found.status == .truncated)
        var left = 50
        let partial = tree.forms(discovery: { left -= 1; return left > 0 })
        #expect(partial.nodes.starts(with: tree.usual().nodes) && partial.status == .truncated)
    }

    @Test func cyclesEnd() {
        var tree = dense().tree
        tree.children[2]!.append(0)
        #expect(tree.forms().status == .truncated)
    }

    @Test func listedControlsKeepFieldsAndFocusInOrder() {
        let roles = Array(repeating: "AXLink", count: 200) + ["AXButton", "AXTextField", "AXCheckBox"]
        let nodes = Array(roles.indices)
        let kept = AXFormRank.choose(nodes, limit: 160, focused: 199, role: { roles[$0] })
        #expect(kept.count == 160 && kept == kept.sorted())
        #expect([199, 200, 201, 202].allSatisfy(kept.contains) && kept.first == 0)
        #expect(AXFormRank.choose(nodes, limit: 203, role: { _ in Issue.record("No ranking needed"); return "" }) == nodes)
    }
}
