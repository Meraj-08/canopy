import AppKit
import CanopyEngine

extension Workspace {
    // Exercises the same parser, run queue, foreground checks and receipts as the editor.
    func workflowSmokeTest() async {
        func run(_ source: String, expected: Phase, verified: Int) async -> RunReceipt {
            let last = receipts.first?.id
            instructions = source
            runSteps()
            await task?.value
            print(outcome, desktopStatus)
            guard let receipt = receipts.first, receipt.id != last,
                  receipt.phase == expected, receipt.verifiedGoals == verified,
                  let data = try? JSONEncoder().encode(receipt),
                  let json = String(data: data, encoding: .utf8),
                  !json.contains("Canopy workflow") else { exit(1) }
            print("RECEIPT", json)
            return receipt
        }

        let first = await run("कैलकुलेटर खोलो\nInspect it\nOpen Calculator", expected: .complete, verified: 3)
        guard first.actions <= 1, desktopStatus.contains(" × "), desktopStatus.contains("already active") else { exit(1) }

        let blocked = await run("Inspect TextEdit\nDraft in TextEdit: Canopy workflow should not run",
                                expected: .blocked, verified: 0)
        guard blocked.actions == 0, blocked.goals.count == 1,
              NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.calculator" else { exit(1) }

        let draft = await run("Draft in TextEdit: Canopy workflow · नमस्ते\nInspect TextEdit\nOpen Calculator\nInspect it",
                              expected: .complete, verified: 4)
        guard draft.actions == 3, receipts.count == 3, desktopStatus.contains("Draft-"),
              desktopStatus.components(separatedBy: " × ").count == 3 else { exit(1) }
        print("Workflow checks passed")
        exit(0)
    }
}
