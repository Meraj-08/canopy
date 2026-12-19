import AppKit
import CanopyBrainClient
import CanopyDesktop
import CanopyEngine

extension Workspace {
    var plan: [Intent]? { try? WorkflowPlan.parse(instructions, previous: previousApp) }

    func runFixture() {
        guard !running, let steps = plan else { return }
        let grant: ExecutionBroker.Grant
        do { grant = try ExecutionBroker.local(instructions) }
        catch ExecutionBroker.Failure.busy { desktopStatus = "Busy"; return }
        catch { desktopStatus = "Read-only • writer unavailable"; return }
        running = true
        desktopStatus = ""
        localExcerpt = nil
        outcome = "Running"
        task = Task {
            defer { task = nil; running = false }
            var goals = [AutonomousGoal]()
            for step in steps {
                goals.append(AutonomousGoal(step, grant: grant, workspace: self, prior: goals.last))
            }
            let run = await ExecutionEngine().execute(goals) { [self] event in
                progress = event.detail
                switch event.phase {
                case .verified, .uncertain, .blocked, .stopped:
                    desktopStatus += event.detail + "\n"
                default: break
                }
            }
            ExecutionBroker.shared?.finish(grant, stopped: Task.isCancelled, uncertain: run.phase == .uncertain)
            let receipt = RunReceipt(run)
            receipts = [receipt] + receipts.prefix(19)
            if recordingHistory {
                do { try receiptArchive.append(receipt) }
                catch { print(error.localizedDescription); exit(1) }
            }
            outcome = run.complete ? "Complete" : (Task.isCancelled ? "Stopped" : "Incomplete")
            desktopStatus += "Verified \(run.events.filter { $0.phase == .verified }.count)/\(steps.count) · \(run.actions) action\(run.actions == 1 ? "" : "s") · \(run.observations) observations"
            desktopStatus += "\n" + receipt.summary
        }
    }

    func engineSmokeTest() async {
        instructions = "Open Calculator then open Calculator"
        runFixture()
        await task?.value
        print(outcome, desktopStatus)
        guard outcome == "Complete", desktopStatus.contains("already active") else { exit(1) }
        instructions = "Find trains from Bengaluru to Mysore then save result to TextEdit"
        runFixture()
        for _ in 0..<100 where progress != "Reading matching page values…" && running {
            try? await Task.sleep(for: .milliseconds(15))
        }
        guard running, section == .browser else { exit(1) }
        stop()
        await task?.value
        print(outcome, desktopStatus)
        guard outcome == "Stopped", previousApp == .calculator, desktopStatus.contains("Verified 0/2"),
              !desktopStatus.contains("Draft-") else { exit(1) }
        runFixture()
        await task?.value
        print(outcome, desktopStatus)
        guard outcome == "Complete", previousApp == .textEdit, desktopStatus.contains("ixigo.com"),
              desktopStatus.contains("Draft-"), desktopStatus.contains("Verified 2/2") else { exit(1) }
        exit(0)
    }

    // Opt-in local acceptance check. Opens only named applications and never edits user documents.
    func desktopSmokeTest() async {
        for (phrase, expected) in [("कैलकुलेटर खोलो", MacApp.calculator), ("Open TextEdit", .textEdit)] {
            instructions = phrase
            runFixture()
            await task?.value
            print(phrase, outcome, desktopStatus)
            guard outcome == "Complete", previousApp == expected else { exit(1) }
        }
        if AXIsProcessTrusted() {
            do { try await Desktop.checkTextEditWindow() }
            catch { print("Placement failed", error.localizedDescription); exit(1) }
        } else {
            instructions = "Move it left"
            runFixture()
            await task?.value
            guard outcome == "Incomplete", desktopStatus.contains("Accessibility") else { exit(1) }
            print("Placement correctly blocked without permission")
        }
        for (phrase, expected) in [("Play rock paper scissors",SectionName.camera), ("पोस्टर बनाओ",.poster), ("Open web workspace",.browser)] {
            instructions = phrase
            runFixture()
            await task?.value
            try? await Task.sleep(for: .milliseconds(450))
            guard section == expected else { exit(1) }
            print("Opened", section.rawValue)
        }
        exit(0)
    }
}
