import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

/// Reading larger windows in full. Described windows only, no Accessibility calls.
@MainActor
struct AXReadCacheTests {
    private func error(_ error: AXError) throws -> CFTypeRef {
        var error = error
        return try #require(AXValueCreate(.axError, &error))
    }

    @Test func oneFetchServesEveryAttribute() {
        var fetches = 0, live: [String] = []
        let cache = AXReadCache<Int>(fetch: { _ in
            fetches += 1
            return [kAXTitleAttribute: .value("Save" as CFString), kAXDescriptionAttribute: .absent]
        }, live: { live.append("\($0) \($1)"); return "live" as CFString })
        #expect(cache.rawLabel(1) == "Save" && cache.string(1, kAXDescriptionAttribute) == "" && fetches == 1 && live.isEmpty)
        // Not in the batch, so it is read when it is needed.
        #expect(cache.string(1, kAXValueAttribute) == "live" && live == ["1 AXValue"])
        _ = cache.rawLabel(2)
        #expect(fetches == 2)
    }

    @Test func aFailedAttributeIsNeverTakenAsMissing() throws {
        let keys = ["a", "b", "c", "d", "e"]
        let facts = AXReadCache<Int>.facts(keys, ["x" as CFString, try error(.noValue), try error(.attributeUnsupported),
                                                  try error(.cannotComplete), kCFNull])
        guard case .value = facts["a"], case .absent = facts["b"], case .absent = facts["c"] else {
            Issue.record("Unexpected facts"); return
        }
        #expect(facts["d"] == nil && facts["e"] == nil)
        #expect(AXReadCache<Int>.facts(keys, []).isEmpty)
        // A whole batch that failed leaves every read to the live path.
        let cache = AXReadCache<Int>(fetch: { _ in [:] }, live: { _, _ in "live" as CFString })
        #expect(cache.fact(1, kAXRoleAttribute) == nil && cache.string(1, kAXRoleAttribute) == "live")
    }

    @Test func framesNeedBothParts() throws {
        var origin = CGPoint(x: 3, y: 4), size = CGSize(width: 5, height: 6)
        let position = try #require(AXValueCreate(.cgPoint, &origin)), extent = try #require(AXValueCreate(.cgSize, &size))
        let cache = AXReadCache<Int>(fetch: { node in
            [kAXPositionAttribute: .value(position), kAXSizeAttribute: node == 1 ? .value(extent) : .absent]
        }, live: { _, _ in nil })
        #expect(cache.frame(1) == CGRect(x: 3, y: 4, width: 5, height: 6) && cache.frame(2) == nil)
    }

    // MARK: - Larger windows

    private struct Row { let role: String, label: String, parent: Int }

    /// A window with `count` nodes in rows of a text and a cell.
    private func window(_ count: Int, last: [(String, String)] = []) -> [Row] {
        var rows = [Row(role: "AXWindow", label: "Orders", parent: -1)]
        while rows.count < count - last.count {
            let index = rows.count
            rows.append(index % 10 == 1 ? Row(role: "AXGroup", label: "", parent: 0)
                        : Row(role: "AXStaticText", label: "Order line \(index)", parent: index - (index - 1) % 10))
        }
        return rows + last.map { Row(role: $0.0, label: $0.1, parent: 0) }
    }

    private func read(_ rows: [Row], display: (String) -> String = { $0 }, growth: () -> Bool = { true }) -> (tree: AXTraversal<Int>, scan: AXWindowScan<Int>) {
        let children = Dictionary(grouping: rows.indices.dropFirst(), by: { rows[$0].parent })
        let reader = AXNodeReader<Int>(
            text: { $1 == kAXRoleAttribute ? rows[$0].role : $1 == kAXTitleAttribute ? rows[$0].label : "" },
            frame: { CGRect(x: 0, y: $0 * 10, width: 9, height: 9) }, parent: { rows[$0].parent < 0 ? nil : rows[$0].parent },
            children: { node, limit in
                let all = children[node] ?? []
                return (Array(all.prefix(max(0, limit))), all.count > limit ? .truncated : .complete)
            }, acceptsText: { rows[$0].role == "AXTextField" })
        let tree = AXTraversal.scanForForms(0, limit: 1_200, base: 400, withinBudget: { true }, withinGrowth: growth,
                                            withinDiscovery: { true }, role: { rows[$0].role }, children: reader.children)
        return (tree, AXWindowScan(tree, root: 0, bundle: "com.example.app", general: true, reader: reader,
                                   label: { display(reader.rawLabel($0)) }))
    }

    @Test func guideRescanUsesDisplayedNameForNewAndExistingGroups() throws {
        let filter = PromptInjectionFilter()
        func scan(_ labels: [String]) -> AXWindowScan<Int> {
            let rows = [Row(role: "AXWindow", label: "Window", parent: -1)]
                + labels.map { Row(role: "AXButton", label: $0, parent: 0) }
            return read(rows, display: filter.axDisplayLabel).scan
        }

        #expect(scan(["Open", "Other"]).keepsGuide(1, named: "Open", group: nil))
        #expect(!scan(["Other", "Open"]).keepsGuide(1, named: "Open", group: nil))
        #expect(!scan(["Other"]).keepsGuide(1, named: "Open", group: nil))
        let unrelated = scan(["Other", "Open", "Open"])
        let otherGroup = try #require(unrelated.groups["Open"])
        #expect(!unrelated.keepsGuide(1, named: "Open", group: otherGroup))

        let prefix = String(repeating: "Open project ", count: 8)
        let name = filter.axDisplayLabel(prefix + "A")
        try #require(name.count == 96 && name == filter.axDisplayLabel(prefix + "B"))
        #expect(scan([prefix + "A"]).keepsGuide(1, named: name, group: nil))
        let pair = scan([prefix + "A", prefix + "B"])
        #expect(!pair.keepsGuide(1, named: name, group: nil))
        let group = try #require(pair.groups[name])
        #expect(scan([prefix + "A", prefix + "B"]).keepsGuide(1, named: name, group: group))
        #expect(!scan([prefix + "A", "Other"]).keepsGuide(1, named: name, group: group))
        #expect(!scan([prefix + "A", prefix + "B", prefix + "C"]).keepsGuide(1, named: name, group: group))

        let masked = "Open [redacted]"
        let maskedGroup = try #require(scan([masked, masked]).groups[masked])
        #expect(scan([masked, masked]).keepsGuide(1, named: masked, group: maskedGroup))
        let privateLabel = prefix + "Visa 4111 1111 1111 1111"
        #expect(filter.axDisplayLabel(privateLabel).isEmpty)
        let blocked = scan([prefix + "A", privateLabel])
        #expect(!blocked.keepsGuide(1, named: name, group: nil))
        #expect(!blocked.groups.keys.contains(privateLabel))
    }

    private func allows(_ tree: AXTraversal<Int>) -> Bool {
        DesktopActionExecutor.scanAllows("ax_press", scan: tree.status, layer: .complete, general: true)
    }

    @Test func aWindowPastTheOldLimitIsReadInFull() {
        let (tree, scan) = read(window(1_100, last: [("AXTextField", "City"), ("AXButton", "Next")]))
        #expect(tree.nodes.count == 1_100 && allows(tree))
        #expect(scan.controls.count == 2 && !scan.blocked && !scan.human)
    }

    @Test func whatTheOldLimitCouldNotSeeStillStopsIt() {
        #expect(read(window(1_100, last: [("AXSecureTextField", "")])).scan.blocked)
        #expect(read(window(1_100, last: [("AXStaticText", "Verify you are human")])).scan.human)
        #expect(read(window(1_100, last: [("AXButton", "482193 is your verification code")])).scan.privateWindow != nil)
        let twins = read(window(1_100, last: [("AXButton", "Open"), ("AXButton", "Open")])).scan
        #expect(twins.groups["Open"]?.complete == true && twins.groups["Open"]?.members.count == 2)
    }

    @Test func aWindowPastTheNewLimitStillBlocksInput() {
        let (tree, scan) = read(window(1_500, last: [("AXTextField", "City")]))
        #expect(tree.status == .truncated && !allows(tree))
        #expect(!scan.controls.isEmpty)
    }

    @Test func aSlowAppKeepsTheOldAmountAndStaysBlocked() {
        let slow = read(window(1_100, last: [("AXTextField", "City")]), growth: { false })
        #expect(slow.tree.status == .truncated && !allows(slow.tree))
        #expect(slow.tree.nodes.count >= 400 && slow.tree.nodes.count <= 400 + 160)
        // A window that always fit is not affected by it.
        let small = read(window(390, last: [("AXTextField", "City")]), growth: { false })
        #expect(small.tree.nodes.count == 390 && allows(small.tree))
    }

    @Test func bothScansReadTheSameNodes() {
        struct Plain: Equatable { let id: Int }
        let children = [0: [1, 2, 1], 1: [2, 3], 3: [0]]
        let fast = AXTraversal.scan([0], limit: 9, withinBudget: { true }) { id, _ in (children[id] ?? [], .complete) }
        let plain = AXTraversal.scan([Plain(id: 0)], limit: 9, withinBudget: { true }) { node, _ in
            ((children[node.id] ?? []).map(Plain.init), .complete)
        }
        #expect(fast.nodes == [0, 1, 2, 3] && Set(plain.nodes.map(\.id)) == Set(fast.nodes))
    }

    /// Checking grows with the window, not with its square. CPU time, so a busy
    /// machine does not matter. One node in eight is a same-named button.
    @Test func checkingAWindowGrowsWithItsSize() {
        func cost(_ count: Int) -> UInt64 {
            let rows = window(count, last: Array(repeating: ("AXButton", "Details"), count: count / 8))
            return (0..<3).map { _ in
                let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
                let scan = read(rows).scan
                #expect(scan.groups["Details"]?.members.count == count / 8)
                return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - started
            }.min() ?? 0
        }
        let small = cost(400), large = cost(1_200)
        #expect(large < small * 7)
    }
}
