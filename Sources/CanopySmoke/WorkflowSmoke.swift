import AppKit
import CanopyEngine

private extension BenchmarkScenario {
    var command: String {
        switch self {
        case .calculator: "कैलकुलेटर खोलो\nInspect it\nOpen Calculator"
        case .wrongTarget: "Inspect TextEdit\nDraft in TextEdit: Canopy workflow should not run"
        case .crossApp: "Draft in TextEdit: Canopy workflow · नमस्ते\nInspect TextEdit\nOpen Calculator\nInspect it"
        case .trainHandoff: "कैलकुलेटर खोलो\nFind trains from Bengaluru to Mysore\nSave result to TextEdit\nInspect TextEdit"
        }
    }

    @MainActor
    func matches(_ status: String) -> Bool {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        switch self {
        case .calculator:
            return status.contains(" × ") && status.contains("already active") && front == "com.apple.calculator"
        case .wrongTarget:
            return status.contains("Open the requested app") && front == "com.apple.calculator"
        case .crossApp:
            return status.contains("Draft-") && status.components(separatedBy: " × ").count == 3
                && front == "com.apple.calculator"
        case .trainHandoff:
            return status.contains("Draft-") && status.contains(" × ") && status.contains("www.ixigo.com/")
                && status.localizedCaseInsensitiveContains(" trains") && front == "com.apple.TextEdit"
        }
    }
}

extension Workspace {
    // No command text, file names or URLs are included in the benchmark output.
    func workflowSmokeTest() async {
        let args = CommandLine.arguments
        let online = args.contains("--include-trains")
        let iterations: Int
        if let option = args.firstIndex(of: "--rounds") {
            guard option + 1 < args.count, let n = Int(args[option + 1]), (1...10).contains(n)
            else { print("Choose between 1 and 10 rounds."); exit(2) }
            iterations = n
        } else { iterations = 1 }

        var attempts = [BenchmarkAttempt]()
        var halted = false
        for _ in 0..<iterations {
            for scenario in BenchmarkScenario.allCases where online || scenario != .trainHandoff {
                // Count remaining checks as failures when a safety precondition fails.
                // In particular, do not test the wrong-app guard with TextEdit active.
                if halted || (scenario == .wrongTarget &&
                    NSWorkspace.shared.frontmostApplication?.bundleIdentifier != "com.apple.calculator") {
                    attempts.append(.init(scenario: scenario, receipt: nil, evidenceMatched: false))
                    halted = true
                    continue
                }
                let last = receipts.first?.id
                instructions = scenario.command
                runFixture()
                await task?.value
                let receipt = receipts.first.flatMap { $0.id != last ? $0 : nil }
                let attempt = BenchmarkAttempt(scenario: scenario, receipt: receipt,
                                               evidenceMatched: scenario.matches(desktopStatus))
                attempts.append(attempt)
                halted = !attempt.passed
            }
        }
        let report = BenchmarkReport(attempts)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(report) else { exit(2) }
        FileHandle.standardOutput.write(data + Data([10]))
        exit(report.passed ? 0 : 1)
    }
}
