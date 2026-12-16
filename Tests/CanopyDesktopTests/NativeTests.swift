import Foundation
import Testing
@testable import CanopyDesktop

struct NativeTests {
    @Test func navigationRequiresOneExactEnabledButton() throws {
        let back = Control(id: "1", label: "Back", role: "AXButton",
                           frame: CGRect(x: 1, y: 2, width: 12, height: 18), enabled: true)
        #expect(try AccessibleSession.resolve(.press, label: "back", in: [back]) == back)
        #expect(throws: ControlError.ambiguous) {
            try AccessibleSession.resolve(.press, label: "Back", in: [back, back])
        }
        for label in ["Send", "Delete", "Back now", ""] {
            #expect(throws: ControlError.blocked) {
                try AccessibleSession.resolve(.press, label: label, in: [back])
            }
        }
    }

    @Test func searchRejectsEmbeddedCommandsAndWrongRole() {
        for query in ["", "hi\nreturn", String(repeating: "x", count: 513)] {
            #expect(throws: ControlError.blocked) {
                try AccessibleSession.resolve(.search(query), label: "", in: [])
            }
        }
        let text = Control(id: "1", label: "Search", role: "AXTextField",
                           frame: CGRect(x: 1, y: 2, width: 12, height: 18), enabled: true)
        #expect(throws: ControlError.missing) {
            try AccessibleSession.resolve(.search("हिंदी"), label: "", in: [text])
        }
    }

    @Test func scrollChecksDirectionAndRange() throws {
        let start = ScrollRange(minimum: 0, maximum: 100, value: 90)
        let end = ScrollRange(minimum: 0, maximum: 100, value: 100)
        #expect(try start.destination(for: .scrollDown) == 100)
        #expect(start.moved(to: end, operation: .scrollDown))
        #expect(!start.moved(to: end, operation: .scrollUp))
        #expect(throws: ControlError.blocked) { try end.destination(for: .scrollDown) }
    }
}
