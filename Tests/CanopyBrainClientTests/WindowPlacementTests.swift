import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Grounded window changes")
struct WindowPlacementTests {
    let monitor = CGRect(x: -1920, y: -100, width: 1920, height: 1040)
    let window = CGRect(x: -1800, y: 20, width: 800, height: 600)

    @Test func accountsForMonitorOriginAndDock() {
        func place(_ position: String) -> CGRect? {
            WindowPlacement.destination(position: position, window: window, workArea: monitor)
        }
        #expect(place("left") == CGRect(x: -1920, y: -100, width: 960, height: 1040))
        #expect(place("right") == CGRect(x: -960, y: -100, width: 960, height: 1040))
        #expect(place("bottom left") == CGRect(x: -1920, y: 420, width: 960, height: 520))
        #expect(place("top right") == CGRect(x: -960, y: -100, width: 960, height: 520))
        #expect(place("center") == CGRect(x: -1360, y: 120, width: 800, height: 600))
        #expect(place("maximize") == monitor)
        #expect(place("somewhere") == nil)
    }

    @Test func verifyPositionAndSize() {
        #expect(WindowPlacement.matches(window, window.offsetBy(dx: 1, dy: -1)))
        #expect(!WindowPlacement.matches(window, window.offsetBy(dx: 10, dy: 0)))
        #expect(!WindowPlacement.matches(window, window.insetBy(dx: 0, dy: 3)))
    }

    @Test @MainActor func namedTargetMustOwnWindow() throws {
        let command = #"{"cmd_id":"c","kind":"move_window","args":{"app":"TextEdit","position":"left"}}"#
        let action = try JSONDecoder().decode(DesktopAction.self, from: Data(command.utf8))
        #expect(WindowPlacement.matchesTarget(action, bundle: "com.apple.TextEdit"))
        #expect(!WindowPlacement.matchesTarget(action, bundle: "com.apple.Safari"))
        let unknown = try JSONDecoder().decode(DesktopAction.self, from: Data(command.replacingOccurrences(of: "TextEdit", with: "*").utf8))
        #expect(!WindowPlacement.matchesTarget(unknown, bundle: "com.apple.TextEdit"))
    }
}
