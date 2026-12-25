import Foundation
import Testing
@testable import CanopyBrainClient

/// The whole-task suite simulates this Mac. Its run and ask answers must be the real ones.
struct MacDecisionsTests {
    private struct Fixture: Decodable { let cases: [Case] }
    private struct Case: Decodable {
        let kind, bundle, decision: String
        let role, label, menu, keys, url, page: String?
    }

    private func risk(_ item: Case) throws -> ActionRisk {
        var control = RiskControl(role: item.role ?? "AXMenuItem", bundle: item.bundle)
        control.label = item.label ?? ""
        switch item.kind {
        case "press", "focus":
            control.focusOnly = ["AXTextField", "AXTextArea"].contains(control.role)
            control.web = item.page != nil
            control.page = item.page
            control.url = item.url
            return item.kind == "focus" ? ActionRisk.focus(control) : ActionRisk.drivePress(control)
        case "menu":
            control.surface = .menu
            control.menuBar = item.menu
            return ActionRisk.drivePress(control)
        case "choice":
            control.role = "AXMenuItem"
            control.surface = .menu
            control.isChoice = true
            control.choiceOf = item.label ?? ""
            control.label = item.menu ?? ""
            return ActionRisk.drivePress(control)
        default:
            let keys = try #require(item.keys)
            var field = RiskControl(role: "AXTextArea", bundle: item.bundle)
            var selection: NSRange?
            if keys == "return" {
                switch item.bundle {
                case "com.apple.TextEdit", "com.apple.Notes":
                    selection = NSRange(location: 0, length: 0)
                case "com.apple.finder":
                    field.role = "AXTextField"
                    field.label = "plan.txt"
                case "com.apple.reminders":
                    field.role = "AXTextField"
                    field.label = "Title"
                case "com.apple.Preview":
                    field.role = "AXTextField"
                    field.label = "Page"
                default:
                    break
                }
            }
            return ActionRisk.shortcut(keys, bundle: item.bundle, field: field, selection: selection)
        }
    }

    @Test func simulatedMacGivesTheRealAnswers() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "protocol/mac-decisions-v1.json"))
        let cases = try JSONDecoder().decode(Fixture.self, from: data).cases
        #expect(cases.count >= 30)
        for item in cases {
            let name = "\(item.kind) \(item.bundle) \(item.label ?? item.keys ?? "")"
            switch try risk(item) {
            case .run: #expect(item.decision == "run", "\(name)")
            case .ask: #expect(item.decision == "ask", "\(name)")
            case .refuse(let reason): Issue.record("\(name) is refused: \(reason)")
            }
        }
    }

    /// The simulated Mac asks before every text edit without looking it up.
    @MainActor @Test func everyTextEditAsks() {
        for bundle in ["com.apple.TextEdit", "com.apple.Notes", "com.apple.finder", "com.apple.reminders",
                       "com.apple.Safari", "com.apple.Preview", "com.apple.mail"] {
            var field = RiskControl(role: "AXTextArea", bundle: bundle)
            field.label = "Note"
            #expect(GeneralAction.reviewedText("milk\neggs", into: field, replaces: false).asks)
        }
    }
}
