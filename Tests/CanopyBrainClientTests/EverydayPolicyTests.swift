import Foundation
import Testing
@testable import CanopyBrainClient

struct EverydayPolicyTests {
    /// Independent candidates, never a dispatch or an approval of a previous step.
    @Test func offlineEverydayPolicy() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let csv = try String(contentsOf: root.appendingPathComponent("benchmarks/everyday/controls.csv"),
                             encoding: .utf8)
        let bundles = ["F": "finder", "T": "TextEdit", "N": "Notes", "R": "reminders", "C": "iCal",
                       "S": "Safari", "P": "Preview", "M": "mail", "Y": "systempreferences"]
        var candidates = 0
        for row in csv.split(whereSeparator: \.isNewline).dropFirst() {
            // Fixed fixture contains no embedded commas or quotes. T1 quotes a leading space.
            let cells = row.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
            try #require(cells.count == 9)
            let id = cells[0], step = cells[1], role = cells[3]
            let bundle = "com.apple." + (try #require(bundles[String(id.prefix(1))]))
            let editor = ["AXTextField", "AXTextArea"].contains(role)
            var control = RiskControl(role: role, label: cells[4], bundle: bundle)
            control.focusOnly = editor
            if role == "AXMenuItem" {
                control.surface = .menu
                control.menuBar = cells[5].contains("Edit") ? "Edit" : (id == "P2" ? "View" : "File")
            }
            if role == "AXLink" {
                control.web = true
                control.page = "file:///fixture/schedule.html"
                control.url = "file:///fixture/schedule.html" + cells[7]
            }
            let risk: ActionRisk
            switch cells[2] {
            case "shortcut":
                risk = .shortcut(cells[6], bundle: bundle, field: editor ? control : nil,
                                 menuItem: role == "AXMenuItem" ? control : nil)
            case "type":
                let value = cells[8].trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                risk = .text(value, into: control, replaces: ["F2", "T2", "C1"].contains(id))
            case "click": risk = .press(control)
            case "double_click":
                print("Policy", id, step, "unsupported")
                candidates += 1
                continue
            default: continue
            }
            candidates += 1
            print("Policy", id, step, risk)
        }
        #expect(candidates == 43)
    }
}
