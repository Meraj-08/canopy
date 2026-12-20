import Foundation
import Testing
@testable import CanopyBrainClient

struct AXTreeCrawlerTests {
    typealias Item = AXTreeCrawler.Attributes
    private let screen = CGRect(x: 0, y: 0, width: 600, height: 400)

    private func crawl(_ items: [Item], _ links: [Int: [Int]], config: AXCrawlConfig = .init(),
                       value: (Int) -> String = { _ in "" }) -> AXTreeSnapshot {
        AXTreeCrawler(config: config).crawl(root: 0, pid: 23, appName: "Test", bundleId: "test",
            screens: [screen], attributes: { items[$0] }, value: value) { node, attribute, offset, limit in
                guard attribute == "AXChildren" else { return [] }
                return Array((links[node] ?? []).dropFirst(offset).prefix(limit))
            }
    }

    @Test func deepWebTreeClipsDescendantsAndPropagatesHiddenState() {
        let roles = ["AXWindow", "AXSplitGroup", "AXTabGroup", "AXTab", "AXGroup", "AXGroup",
                     "AXToolbar", "AXSheet", "AXDialog", "AXWebArea", "AXScrollArea"]
        var items = roles.map { Item(role: $0, frame: screen) }
        items[10].frame = CGRect(x: 100, y: 50, width: 200, height: 150)
        items += [
            Item(role: "AXButton", frame: CGRect(x: 110, y: 60, width: 20, height: 20)),
            Item(role: "AXLink", frame: CGRect(x: 290, y: 80, width: 20, height: 20)),
            Item(role: "AXButton", frame: CGRect(x: 30, y: 80, width: 20, height: 20)),
            Item(role: "AXGroup", hidden: true),
            Item(role: "AXLink", frame: CGRect(x: 110, y: 60, width: 20, height: 20))
        ]
        var edges = Dictionary(uniqueKeysWithValues: (0..<10).map { ($0, [$0 + 1]) })
        edges[10] = [11, 12, 13, 14]
        edges[14] = [15, 0]
        let result = crawl(items, edges, config: .init(pageSize: 2))
        #expect(result.nodes.count == items.count)
        #expect(result.nodes.last?.depth == 12)
        #expect(result.nodes.suffix(5).map(\.visibility) == [.visible, .clipped, .offscreen, .offscreen, .offscreen])
        #expect(result.truncationReasons.isEmpty)
    }

    @Test func pagesSpecializedLinksInOrderAndDeduplicatesAliases() {
        let roles = ["AXApplication", "AXWindow", "AXSheet", "AXTabGroup", "AXTab", "AXScrollArea", "AXLink"]
        let links = [0: ["AXWindows": [1], "AXChildren": [1]], 1: ["AXSheets": [2], "AXChildren": [3]],
                     3: ["AXTabs": [4]], 4: ["AXChildren": [5]], 5: ["AXContents": [6]]]
        let result = AXTreeCrawler(config: .init(pageSize: 1)).crawl(
            root: 0, pid: 1, appName: "", bundleId: "", screens: [],
            attributes: { Item(role: roles[$0]) }, value: { _ in "" }
        ) { id, name, offset, count in
            #expect(count == 1)
            return Array((links[id]?[name] ?? []).dropFirst(offset).prefix(count))
        }
        #expect(result.nodes.map(\.role) == roles)
        #expect(result.visitedCount == 7)
    }

    @Test func privateSubtreesNeverReadValuesOrLeakLabels() throws {
        let fields = [
            Item(role: "AXSecureTextField", title: "canary"),
            Item(role: "AXTextField", subrole: "AXSecureTextField", description: "canary"),
            Item(role: "AXGroup", identifier: "password-canary"),
            Item(role: "AXWindow", title: "Private Browsing canary"),
            Item(role: "AXWebArea", title: "canary", protected: true),
            Item(role: "AXTextField", title: "canary", placeholder: "Password")
        ]
        let result = crawl([Item(role: "AXGroup")] + fields + [Item(role: "AXLink", title: "canary")],
                           [0: [1, 2, 3, 4, 5, 6], 3: [7], 4: [7], 5: [7]]) { id in
            #expect(id == 0)
            return ""
        }
        #expect(result.secureFieldsRedacted == fields.count)
        #expect(result.visitedCount == fields.count + 1)
        #expect(result.nodes.dropFirst().allSatisfy { $0.isSecure && $0.value == "[REDACTED:SECURE_FIELD]" })
        #expect(!String(decoding: try JSONEncoder().encode(result), as: UTF8.self).contains("canary"))
        #expect(!result.renderForModel().contains("canary"))
    }

    @Test func inaccessibleMetadataSkipsBranchAndReportsIncompleteSnapshot() {
        enum Failure: Error { case denied }
        let result = AXTreeCrawler().crawl(root: 0, pid: 1, appName: "", bundleId: "", screens: [],
            attributes: { id in
                if id == 1 { throw Failure.denied }
                return Item(role: id == 0 ? "AXGroup" : "AXButton")
            }, value: { id in
                #expect(id != 1)
                return ""
            }, children: { id, _, _, _ in
                #expect(id != 1)
                return id == 0 ? [1, 2] : []
            })
        #expect(result.nodes.map(\.role) == ["AXGroup", "AXButton"])
        #expect(result.truncationReasons == [.inaccessible])
    }

    @Test func stableKeysDistinguishSiblingsAcrossUnrelatedInsertions() {
        let item = Item(role: "AXButton", identifier: "save", title: "Save")
        let items = [Item(role: "AXGroup"), item, item, Item(role: "AXLink"),
                     Item(role: "AXButton", subrole: "AXCloseButton", identifier: "save", title: "Save"),
                     Item(role: "AXButton", identifier: "other", title: "Save"),
                     Item(role: "AXButton", identifier: "save", title: "Save As")]
        let first = crawl(items, [0: [1, 2, 4, 5, 6]])
        let second = crawl(items, [0: [3, 1, 2, 4, 5, 6]]) { _ in "changed" }
        #expect(Set(first.nodes.map(\.stableKey)).count == 6)
        #expect(first.nodes.dropFirst().map(\.stableKey) == second.nodes.dropFirst(2).map(\.stableKey))
    }

    @Test func budgetIncludesFilteredContainersAndReportsActualTruncation() {
        let items = [Item(role: "AXGroup"), Item(role: "AXWebArea"), Item(role: "AXButton")]
        let links = [0: [1], 1: [2]]
        let limited = crawl(items, links, config: .init(maxNodes: 2, interactiveRolesOnly: true))
        #expect(limited.nodes.isEmpty && limited.visitedCount == 2)
        #expect(limited.truncatedByBudget && limited.truncationReasons == [.nodes])
        let shallow = crawl(items, links, config: .init(maxDepth: 1))
        #expect(shallow.truncationReasons == [.depth])
        #expect(shallow.renderForModel(maxLines: 1).contains("depth,lines"))
        #expect(crawl(items, links, config: .init(maxDepth: 2, maxNodes: 3)).truncationReasons.isEmpty)
        #expect(crawl(items, links, config: .init(timeoutMs: 0)).truncationReasons == [.time])
    }

    @Test func scansSecretsBeforeShorteningValues() {
        let result = crawl([Item(role: "AXTextArea")], [:], config: .init(maxValueChars: 12)) { _ in
            "sk-proj-abcdefghijklmnopqrstuvwxyz123456"
        }
        #expect(result.truncationReasons == [.text])
        #expect(!result.renderForModel().contains("sk-proj"))
    }
}
