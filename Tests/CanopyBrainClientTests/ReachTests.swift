import AppKit
import Testing
@testable import CanopyBrainClient

@MainActor
struct ReachTests {
    typealias Node = ReachNode<Int>
    typealias Window = ReachWindow<Int>
    let frame = CGRect(x: 0, y: 0, width: 500, height: 500)

    @Test func completeBeyondOldLimits() throws {
        let button = NSButton(title: "Next", target: nil, action: nil)
        let title = button.accessibilityLabel() ?? button.title
        let result = Window.scan(root: 0, bundle: "test") { id in
            id == 0 ? Node(role: "AXWindow", children: Array(1...501), frame: frame)
                : Node(role: "AXButton", title: id == 501 ? "Find" : title, frame: frame)
        }
        guard case .complete(let window) = result else { Issue.record("Incomplete"); return }
        let page = try #require(window.planner(for: .local, goal: "find"))
        #expect(page.controls.first == 501)
        #expect(page.controls.count == 160 && page.omitted == 341)
        #expect(window.groups[title]?.count == 500)
        #expect(window.planner(for: .online("remote")) == nil)
        #expect(window.planner(for: .local, find: "find")?.controls == [501])
    }

    @Test func failures() {
        for count in [1, 5000] {
            let scan = Window.scan(root: 0, bundle: "test") { id in
                id == 0 ? Node(role: "AXWindow", children: Array(1...count)) : nil
            }
            guard case .unfinished = scan else { Issue.record("Partial pass"); return }
        }
        var stop = false
        let cancelled = Window.scan(root: 0, bundle: "test", cancelled: { stop }) { _ in
            stop = true
            return Node(role: "AXWindow")
        }
        guard case .unfinished = cancelled else { Issue.record("Ignored cancellation"); return }
        let scan = Window.scan(root: 0, bundle: "test") { id in
            id == 0 ? Node(role: "AXWindow", children: Array(1...501))
                : Node(role: id == 501 ? "AXSecureTextField" : "AXButton")
        }
        guard case .blocked = scan else { Issue.record("Late blocker missed"); return }
    }
}
