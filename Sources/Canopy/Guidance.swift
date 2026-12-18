import AppKit
import CanopyDesktop
import Combine

// Keep the existing mascot binding inactive. Guide has no speech synthesizer.
@MainActor
final class GuidanceSpeech: ObservableObject {
    let active = false
    func stop() {} // Compatibility with Workspace's shared stop hooks.
}

extension Workspace {
    var guideApp: MacApp? {
        guard let plan, plan.count == 1 else { return nil }
        switch plan[0] {
        case .inspect(let app), .open(let app, _): return app
        default: return nil
        }
    }

    func showGuide() {
        guard !running, let app = guideApp else { return }
        speech.stop()
        running = true
        lastRunWasAgent = false
        outcome = "Guiding"
        task = Task {
            defer {
                cursor.hide()
                speech.stop()
                running = false
                task = nil
            }
            do {
                let target = try await WindowInspection.target(app)
                try Task.checkCancellation()
                guard WindowInspection.remainsVisible(target) else { throw WindowInspection.Failure.changed }
                let caption = WrittenGuide.caption(app: app.rawValue, hindi: hindiGuide)
                desktopStatus = caption + "\n" + target.description
                progress = "Guide · " + app.rawValue
                cursor.show(axFrame: target.bounds, label: progress)

                let deadline = ContinuousClock.now.advanced(by: .seconds(6))
                while cursor.isVisible && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(90))
                    guard WindowInspection.remainsVisible(target) else { throw WindowInspection.Failure.changed }
                }
                outcome = "Guided"
            } catch {
                outcome = Task.isCancelled ? "Stopped" : "Guide ended"
                desktopStatus = Task.isCancelled ? "Guide stopped." : error.localizedDescription
            }
        }
    }

    func guideSmokeTest() async {
        instructions = "कैलकुलेटर खोलो"
        runSteps()
        await task?.value
        guard outcome == "Complete" else { exit(1) }
        let receiptsBefore = receipts
        let process = NSWorkspace.shared.frontmostApplication
        instructions = "Inspect Calculator"
        showGuide()
        for _ in 0..<40 {
            if cursor.isVisible || !running { break }
            try? await Task.sleep(for: .milliseconds(60))
        }
        guard cursor.isVisible, NSWorkspace.shared.frontmostApplication == process else {
            print(outcome, desktopStatus)
            exit(1)
        }
        _ = try? await Desktop.perform(.finder, placement: nil)
        await task?.value
        guard outcome == "Guide ended", !cursor.isVisible, receipts == receiptsBefore else {
            print(outcome, desktopStatus)
            exit(1)
        }
        instructions = "Inspect Calculator"
        showGuide()
        await task?.value
        guard !cursor.isVisible, receipts == receiptsBefore, outcome == "Guide ended" else { exit(1) }
        print("Guide pointed at real Calculator without dispatch. Switching to Finder cleared the cursor and blocked stale guidance.")
        exit(0)
    }
}
