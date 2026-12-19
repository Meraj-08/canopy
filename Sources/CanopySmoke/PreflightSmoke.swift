import AppKit
import CanopyDesktop

extension Workspace {
    func preflightSmokeTest() async {
        instructions = "Open Calculator\nInspect it\nDraft in TextEdit: Canopy preflight\nSave result as PDF"
        guard let steps = plan else { exit(1) }
        let front = NSWorkspace.shared.frontmostApplication
        let before = receipts.count
        let findings = Preflight.check(steps)
        guard !findings.contains(where: \.blocked),
              NSWorkspace.shared.frontmostApplication == front,
              receipts.count == before, !running else {
            print(findings.map(\.message))
            exit(1)
        }
        if !AXIsProcessTrusted() {
            let denied = Preflight.check([.open(.textEdit, nil), .read(.textEdit)])
            guard denied.contains(where: { $0.index == 2 && $0.blocked }) else { exit(1) }
            print("Identified the missing Accessibility grant without asking the OS for access.")
        }
        runFixture()
        await task?.value
        print(outcome, desktopStatus)
        guard receipts.first?.verifiedGoals == 4, receipts.first?.issue == nil,
              previousApp == .preview, outcome == "Complete" else { exit(1) }
        exit(0)
    }
}
