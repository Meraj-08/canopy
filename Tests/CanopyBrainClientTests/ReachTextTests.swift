import AppKit
import Testing
@testable import CanopyBrainClient

extension ReachTests {
    @Test func visibleArea() throws {
        let field = NSTextField(string: "draft")
        let label = NSTextField(labelWithString: "2 matches\nOTP: 123456\n\n" + String(repeating: "🌲", count: 600))
        let items = [
            Node(role: "AXWindow", children: [1], frame: frame),
            Node(role: "AXWebArea", children: [2, 3, 5, 6], title: "Results", frame: frame),
            Node(role: "AXTextField", children: [4], title: "Query", frame: frame),
            Node(role: "AXStaticText", frame: frame, hidden: true, staticText: "hidden"),
            Node(role: "AXStaticText", frame: frame, staticText: field.stringValue),
            Node(role: "AXStaticText", frame: frame.offsetBy(dx: 800, dy: 0), staticText: "outside"),
            Node(role: "AXStaticText", frame: frame, staticText: label.stringValue)
        ]
        guard case .complete(let window) = Window.scan(root: 0, bundle: "test", read: { items[$0] }) else {
            Issue.record("Unexpected refusal"); return
        }
        #expect(window.readArea(named: "Results", for: .online("A"), approvedOnlineRecipient: "B") == nil)
        #expect(window.readArea(named: "Results", for: .online("A"), approvedOnlineRecipient: "A") == nil)
        let read = try #require(window.readArea(named: "Results", for: .local))
        #expect(read.pageTextWasRead && read.requiresWebConfirmation)
        #expect(read.source == .untrustedPage && read.area == 1)
        #expect(read.text.hasPrefix("2 matches") && !read.text.contains("123456"))
        #expect(read.truncated && read.text.utf8.count <= 2048)
        #expect(window.readArea(named: "Query", for: .local, visibleValue: { _ in field.stringValue }) == nil)
        let explicit = window.readArea(named: "Query", for: .local, requestedField: 2, visibleValue: { _ in field.stringValue })
        #expect(explicit?.text == "draft")
    }

    @Test func humanAndAmbiguous() throws {
        let scan = Window.scan(root: 0, bundle: "test") { id in
            id == 0 ? Node(role: "AXWindow", children: [1]) :
                Node(role: "AXStaticText", staticText: String(repeating: " ", count: 1018) + "Verify you are human")
        }
        guard case .human = scan else { Issue.record("Missed challenge"); return }
        let ambiguous = Window.scan(root: 0, bundle: "test") { id in
            id == 0 ? Node(role: "AXWindow", children: [1, 2], frame: frame) :
                Node(role: "AXStaticText", title: "Copy", frame: frame)
        }
        guard case .complete(let window) = ambiguous else { Issue.record("Incomplete"); return }
        #expect(window.readArea(named: "Copy", for: .local) == nil)
    }
}

extension ReachTests {
    @Test func splitSecret() throws {
        let items = [
            Node(role: "AXWindow", children: [1, 2], title: "Main", frame: frame),
            Node(role: "AXStaticText", frame: frame, staticText: "OTP: 12"),
            Node(role: "AXStaticText", frame: frame, staticText: "3456")
        ]
        guard case .complete(let window) = Window.scan(root: 0, bundle: "test", read: { items[$0] })
        else { Issue.record("Expected complete pass"); return }
        #expect(window.readArea(named: "Main", for: .local)?.text == "[REDACTED]")
    }
}
