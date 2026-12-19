import AppKit
import CanopyDesktop

extension Workspace {
    // The test runs only one fixed allowlisted plan. Server responses must match
    // both the source and its compiled intents before anything can execute.
    func plannerSmokeTest() async {
        let expected = "कैलकुलेटर खोलो\nInspect it"
        let before = receipts.count
        for server in LocalProvider.allCases {
            for test in ["truncated", "extra", "unsupported", "valid"] {
                let original = "Canopy fixture " + test
                instructions = original
                provider = server
                modelName = "canopy-test"
                plannerVisible = true
                propose()
                await task?.value
                guard !running, receipts.count == before else { exit(1) }
                if test == "valid" {
                    guard instructions == expected, !plannerVisible, outcome == "Review",
                          plan == [.open(.calculator, nil), .inspect(.calculator)] else {
                        print("Valid fixture rejected", server.rawValue, proposalStatus)
                        exit(1)
                    }
                } else {
                    guard instructions == original, plannerVisible, outcome == "Ready" else { exit(1) }
                    plannerVisible = false
                }
            }
            print(server.rawValue, "validated a multiline proposal without executing it.")
        }
        guard instructions == expected else { exit(1) }
        runFixture()
        await task?.value
        print(outcome, desktopStatus)
        guard outcome == "Complete", receipts.count == before + 1,
              previousApp == .calculator, receipts.first?.verifiedGoals == 2 else { exit(1) }
        exit(0)
    }
}

extension Workspace {
    func propose() {
        guard !running else { return }
        let original = instructions
        running = true
        proposalStatus = "Waiting for the selected local server…"
        task = Task {
            defer { task = nil; running = false }
            do {
                let proposal = try await LocalPlanner.propose(original, model: modelName, provider: provider)
                try Task.checkCancellation()
                guard plannerVisible, instructions == original else {
                    proposalStatus = "Request changed. Propose again."
                    return
                }
                instructions = proposal
                plannerVisible = false
                outcome = "Review"
                desktopStatus = "Original request · " + original + "\nReview every step before running."
            } catch {
                proposalStatus = Task.isCancelled ? "Cancelled" : error.localizedDescription
                outcome = "Ready"
            }
        }
    }
}
