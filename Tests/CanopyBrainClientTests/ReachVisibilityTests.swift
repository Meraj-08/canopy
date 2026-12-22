import AppKit
import Testing
@testable import CanopyBrainClient

extension ReachTests {
    @Test func hiddenAncestorAndOffscreenTwin() throws {
        let items = [
            Node(role: "AXWindow", children: [1, 4], title: "Main", frame: frame),
            Node(role: "AXList", children: [2, 3], frame: frame),
            Node(role: "AXRow", title: "Duplicate", frame: frame),
            Node(role: "AXRow", title: "Duplicate", frame: frame.offsetBy(dx: 700, dy: 0)),
            Node(role: "AXGroup", children: [5], frame: frame, hidden: true),
            Node(role: "AXStaticText", frame: frame, staticText: "hidden")
        ]
        guard case .complete(let window) = Window.scan(root: 0, bundle: "com.apple.finder", read: { items[$0] })
        else { Issue.record("Expected complete pass"); return }
        #expect(window.row(2)?.twins == [2, 3])
        #expect(window.row(3) == nil)
        #expect(window.readArea(named: "Main", for: .local) == nil)
    }
}
