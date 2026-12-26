import ApplicationServices
import Foundation
import Testing
@testable import CanopyBrainClient

/// A node that was read but cannot be traced to the window is never judged. It
/// may be a password field, so the window must refuse input. Described windows only.
@MainActor
struct AXAncestryTests {
    private struct Window {
        var roles = ["AXWindow"], labels = ["Orders"]
        /// Where each node is listed. `parents` is what the node itself reports.
        var listed = [-1], parents: [Int?] = [nil]

        @discardableResult
        mutating func add(_ role: String, _ label: String = "", to parent: Int = 0) -> Int {
            roles.append(role); labels.append(label); listed.append(parent); parents.append(parent)
            return roles.count - 1
        }

        /// A chain of groups whose last one is `depth` levels below the window.
        mutating func nest(_ depth: Int) -> Int {
            (0..<depth).reduce(0) { parent, _ in add("AXGroup", to: parent) }
        }

        /// Texts in groups of ten, up to `count` nodes.
        mutating func fill(to count: Int) {
            var group = 0
            while roles.count < count {
                if roles.count % 10 == 0 || group == 0 { group = add("AXGroup") } else { add("AXStaticText", "Line \(roles.count)", to: group) }
            }
        }
    }

    private func scan(_ window: Window, withinBudget: () -> Bool = { true }) -> AXWindowScan<Int> {
        let children = Dictionary(grouping: window.roles.indices.dropFirst(), by: { window.listed[$0] })
        let reader = AXNodeReader<Int>(
            text: { $1 == kAXRoleAttribute ? window.roles[$0] : $1 == kAXTitleAttribute ? window.labels[$0] : "" },
            frame: { CGRect(x: 0, y: $0 * 10, width: 9, height: 9) }, parent: { window.parents[$0] },
            children: { node, limit in
                let all = children[node] ?? []
                return (Array(all.prefix(max(0, limit))), all.count > limit ? .truncated : .complete)
            }, acceptsText: { ["AXTextField", "AXSecureTextField"].contains(window.roles[$0]) })
        let tree = AXTraversal.scanForForms(0, limit: 1_200, base: 400, withinBudget: withinBudget, withinDiscovery: { true },
                                            role: { window.roles[$0] }, children: reader.children)
        return AXWindowScan(tree, root: 0, bundle: "com.example.app", general: true, reader: reader,
                            label: { reader.rawLabel($0) })
    }

    /// The executor's own decision: a protected field or an unfinished scan refuses.
    private func allows(_ scan: AXWindowScan<Int>) -> Bool {
        !scan.blocked && ["ax_press", "ax_set", "type", "press", "scroll", "pixel_click"].allSatisfy {
            DesktopActionExecutor.scanAllows($0, scan: scan.status(listing: scan.controls.count, layer: .complete),
                                             layer: .complete, general: true)
        }
    }

    @Test(arguments: [0, 380, 900])
    func aSecureFieldIsNeverMissedAtAnyDepth(others: Int) {
        for depth in [0, 21, 22, 23, 24, 40, 62, 63, 64, 90] {
            var window = Window()
            window.add("AXSecureTextField", to: window.nest(depth))
            window.fill(to: others)
            let found = scan(window)
            #expect(!allows(found), "\(depth)")
            // Within the limit it is recognized. Past it the scan is unfinished.
            #expect(found.blocked == (depth <= 62) && (found.status == .complete) == (depth <= 62), "\(depth)")
        }
    }

    @Test(arguments: [0, 380, 900])
    func deepPagesAreStillUsable(others: Int) {
        for depth in [22, 23, 24, 40, 62] {
            var window = Window()
            let form = window.nest(depth)
            let field = window.add("AXTextField", "City", to: form)
            window.fill(to: others)
            let found = scan(window)
            #expect(allows(found) && found.controls == [field], "\(depth)")
            #expect(found.chains[field]?.count == depth + 2 && found.chains[field]?.last == 0)
        }
        var window = Window()
        window.add("AXTextField", "City", to: window.nest(63))
        window.fill(to: others)
        #expect(!allows(scan(window)))
    }

    @Test func anUnreadableParentStopsInput() {
        for role in ["AXSecureTextField", "AXButton", "AXStaticText", "AXGroup"] {
            var window = Window()
            window.add("AXTextField", "City")
            let lost = window.add(role, "Next")
            window.parents[lost] = nil
            let found = scan(window)
            #expect(found.status == .truncated && !allows(found), "\(role)")
        }
        // A lost container hides everything in it.
        var window = Window()
        let group = window.add("AXGroup")
        window.add("AXSecureTextField", to: group)
        window.parents[group] = nil
        #expect(!allows(scan(window)))
    }

    @Test func parentsThatRepeatOrEndElsewhereStopInput() {
        var window = Window()
        let a = window.add("AXGroup"), b = window.add("AXGroup", to: a)
        window.add("AXSecureTextField", to: b)
        #expect(scan(window).blocked)
        window.parents[a] = b
        #expect(!allows(scan(window)))
        window.parents[a] = a
        #expect(!allows(scan(window)))
        // Another window's node, which this window does not list.
        window.parents[a] = window.roles.count
        window.roles.append("AXWindow"); window.labels.append("Other"); window.listed.append(-2); window.parents.append(nil)
        #expect(!allows(scan(window)))
    }

    @Test func theRootNeedsNoParent() {
        var window = Window()
        #expect(allows(scan(window)))
        window.add("AXButton", "Next")
        #expect(allows(scan(window)))
        // The real window reports the app as its parent. It is not followed.
        window.parents[0] = 1
        #expect(allows(scan(window)))
    }

    @Test func aHiddenTwinIsNeverRuledOut() throws {
        var window = Window()
        for name in ["Invoice A", "Invoice B"] {
            let row = window.add("AXRow", name)
            window.add("AXButton", "Details", to: row)
        }
        let before = scan(window), group = try #require(before.groups["Details"])
        let button = try #require(group.members.first?.node)
        #expect(group.place(of: button)?.distinct == true && before.keeps(group, named: "Details"))
        // The check right before the press reads the window again.
        let twin = window.add("AXButton", "Details")
        window.parents[twin] = nil
        let after = scan(window)
        #expect(!after.keeps(group, named: "Details") && !allows(after))
        #expect(after.groups["Details"]?.place(of: button)?.distinct == false)
    }

    @Test func aMovedControlIsNotFoundAgainInAnUnfinishedScan() {
        func again(_ window: Window) -> DesktopObservation? {
            DesktopActionExecutor.reidentificationObservation(
                from: scan(window), layerStatus: .complete, bundle: "com.example.app", scopeID: UUID(), layerRole: nil,
                general: true, controlLimit: 160, roleOf: { window.roles[$0] }, subroleOf: { _ in "" },
                rawLabelOf: { window.labels[$0] }, displayLabelOf: { $0 }, frameOf: { _ in .zero }, enabledOf: { _ in true },
                focusedOf: { _ in false }, presentationStateOf: { _, _ in nil }, referenceFor: { node, _, _ in node })
        }
        var window = Window()
        window.add("AXButton", "Next")
        #expect(again(window) != nil)
        window.parents[window.add("AXGroup")] = nil
        #expect(again(window) == nil)
    }

    @Test func theNodeCutoffIsUnchanged() {
        for count in [1, 399, 400, 401, 800, 1_199, 1_200] {
            var window = Window()
            window.fill(to: count)
            #expect(allows(scan(window)), "\(count)")
            var budget = count
            #expect(allows(scan(window, withinBudget: { budget -= 1; return budget >= -1 })), "\(count)")
            budget = count / 2
            #expect(!allows(scan(window, withinBudget: { budget -= 1; return budget >= 0 })), "\(count)")
        }
        for count in [1_201, 2_000] {
            var window = Window()
            window.fill(to: count)
            #expect(!allows(scan(window)), "\(count)")
        }
    }

    @Test func aWorseStatusIsKept() {
        var window = Window()
        window.parents[window.add("AXButton", "Next")] = nil
        window.add("AXButton", "Back")
        let found = scan(window)
        #expect(found.status(listing: 1, layer: .ambiguous) == .ambiguous)
        #expect(found.status(listing: 1, layer: .unavailable) == .unavailable)
        #expect(found.status(listing: 1, layer: .complete) == .truncated)
        window.parents[1] = 0
        #expect(scan(window).status(listing: 2, layer: .complete) == .complete)
        #expect(scan(window).status(listing: 1, layer: .complete) == .truncated)
    }
}
