import AppKit
import AVFoundation
import CanopyDesktop
import Combine

@MainActor
final class GuidanceSpeech: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?
    @Published private(set) var active = false

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func stop() {
        current = nil
        active = false
        synthesizer.stopSpeaking(at: .immediate)
    }

    @discardableResult
    func speak(_ text: String, language: String) -> Bool {
        stop()
        guard let voice = AVSpeechSynthesisVoice(language: language) else { return false }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        current = utterance
        synthesizer.speak(utterance)
        return true
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                      didStart utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.report(id, speaking: true) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                      didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.report(id, speaking: false) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                      didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor [weak self] in self?.report(id, speaking: false) }
    }

    private func report(_ id: ObjectIdentifier, speaking: Bool) {
        // A stop or replacement invalidates callbacks from the earlier utterance.
        guard let current, ObjectIdentifier(current) == id else { return }
        active = speaking && synthesizer.isSpeaking
        if !speaking { self.current = nil }
    }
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
        guard liveSession.permitsLocalWorkflow, !running, let app = guideApp else { return }
        speech.stop()
        running = true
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
                desktopStatus = target.description
                progress = "Guide · " + app.rawValue
                cursor.show(axFrame: target.bounds, label: "Guide · " + app.rawValue)
                if spokenGuide {
                    let message = hindiGuide ? "कैनोपी सामने वाली विंडो दिखा रहा है।" :
                        "Canopy is pointing to the visible window for " + app.rawValue + "."
                    if !speech.speak(message, language: hindiGuide ? "hi-IN" : "en-IN") {
                        desktopStatus += "\nSelected system voice unavailable."
                    }
                }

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
