import AppKit
import CanopyBrainClient
import SwiftUI

@MainActor
final class WrittenHintController: ObservableObject {
    @Published var question = "" { didSet { blocked = false } }
    @Published private(set) var blocked = false
    @Published var presented = false
    @Published private(set) var request: UUID?
    @Published private(set) var result: String?
    private var pending: Task<Void, Never>?

    func send(toGoogleWithConsent session: LiveSessionController) {
        let reviewed = question
        guard presented, request == nil, result == nil, session.writtenHintsAllowed,
              WrittenHint.validQuestion(reviewed) else { return }
        guard RequestGuard.allows(reviewed) else {
            blocked = true
            return
        }
        let id = UUID()
        request = id
        pending = Task { [weak self, weak session] in
            guard let session, self?.request == id else { return }
            let answer = try? await session.requestWrittenHint(reviewed, request: id)
            guard let self, !Task.isCancelled, self.request == id else { return }
            guard session.writtenHintsAllowed else { cancel(); return }
            request = nil
            pending = nil
            result = answer ?? "Hint unavailable. Check Google access and your spending limit."
        }
    }

    func cancel() {
        request = nil
        pending?.cancel()
        pending = nil
        question = ""
        result = nil
        presented = false
    }
}

enum WrittenHintConfiguration {
    static func available(environment: [String: String], stored: (String) -> Bool) -> Bool {
        let name = "GEMINI_API_KEY"
        return environment[name]?.isEmpty == false || stored(name)
    }
}

struct WrittenHintPanel: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var hints: WrittenHintController
    private typealias Availability = SwiftUI.State<Bool>
    @Availability private var googleAvailable = false

    var body: some View {
        if session.activeMode == .guide {
            if session.waitingForLessonClick, let sample = session.lesson?.sample,
               session.companion.state == .guiding {
                GuidePanelCard(state: .init(appName: sample.appName, instruction: sample.waitingMessage,
                                            outline: .init(rect: sample.frame, label: sample.cue)),
                               send: receive)
            } else if !session.isRunning, session.companion.state == .guiding,
                      let marker = session.annotationStore.items.last, let target = session.boundTarget {
                let name = NSRunningApplication(processIdentifier: target.pid)?.localizedName ?? "Selected window"
                // The outcome renders the filtered answer. The session status can still
                // contain the original reply or a separate warning.
                GuidePanelCard(state: .init(appName: name, stepNumber: marker.stepNumber,
                                            instruction: marker.label ?? "Look for the highlighted area."),
                               previewOnly: true, send: receive)
                    .task(id: marker.targetRevision) {
                        let remove = PipWatchFocus.install(pid: target.pid, observeElement: false,
                                                          guidance: true) { [weak controller = session] in
                            controller?.overlayController.refreshTarget()
                        }
                        defer { remove?() }
                        while !Task.isCancelled && session.annotationStore.items.contains(marker) {
                            session.overlayController.refreshTarget()
                            do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                        }
                    }
            } else if session.writtenHintsAllowed {
                VStack {
                    if googleAvailable { GuideWrittenHintView(state: hints.screen, send: receive) }
                }
                .task {
                    let store = session.keychain
                    let configured = await Task.detached {
                        WrittenHintConfiguration.available(environment: ProcessInfo.processInfo.environment) { name in
                            !store.configuredAccounts([name]).isEmpty
                        }
                    }.value
                    if !Task.isCancelled { googleAvailable = configured }
                }
                .onDisappear {
                    googleAvailable = false
                    hints.cancel()
                }
            }
        }
    }

    private func receive(_ action: GuideAction) {
        guard session.activeMode == .guide else { return }
        switch action {
        case .done:
            if session.waitingForLessonClick { session.emergencyStop(reason: "Guide stopped.") }
            else if !session.isRunning { session.overlayController.clearGuidance() }
        case .showAgain, .nextStep:
            // Only a fresh observation can advance a lesson.
            if session.waitingForLessonClick { session.lesson?.refreshRequested = true }
        case .acknowledgeLiveVoiceUnavailable: break
        case .openHint:
            guard googleAvailable, session.writtenHintsAllowed else { return }
            hints.cancel()
            hints.presented = true
        case .updateHintQuestion(let text):
            guard hints.presented, hints.request == nil else { return }
            hints.question = text
        case .sendHint(let text):
            guard googleAvailable, text == hints.question.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
            hints.send(toGoogleWithConsent: session)
        case .cancelHint, .closeHint: hints.cancel()
        }
    }
}

extension WrittenHintController {
    var screen: GuideWrittenHintState {
        let phase: GuideWrittenHintPhase
        if !presented { phase = .collapsed }
        else if let result { phase = .answered(question: question, answer: result) }
        else if request != nil { phase = .sending(question: question) }
        else { phase = .composing(question: question, secretBlocked: blocked) }
        return .init(isAvailable: true, phase: phase)
    }
}
