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
            question = ""
            result = answer ?? "Hint unavailable. Check the running Brain, Gemini access and spending limit."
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

struct WrittenHintPanel: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var hints: WrittenHintController
    @AppStorage("canopy.localOnly") private var localOnly = false

    var body: some View {
        if session.writtenHintsAllowed && !localOnly {
            Button("Ask Google Gemini 3.5 Flash-Lite for a hint…") { hints.presented = true }
                .controlSize(.small)
                .popover(isPresented: $hints.presented) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Google Gemini 3.5 Flash-Lite").font(.headline)
                        if let result = hints.result {
                            Text(verbatim: result).fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("Send only this question once for a written suggestion. No microphone, screen, files or chat history. Google API charges may apply. Budget up to US$0.25.")
                                .font(.caption)
                            TextField("Your question", text: $hints.question, axis: .vertical)
                                .textFieldStyle(.roundedBorder)
                                .lineLimit(2...6)
                                .disabled(hints.request != nil)
                            if hints.request == nil {
                                Text("\(hints.question.utf8.count) / 512 bytes").font(.caption)
                                if hints.blocked {
                                    Text(RequestGuard.refusal).font(.caption)
                                } else if !WrittenHint.validQuestion(hints.question) {
                                    Text("Enter one line of up to 512 bytes without control or invisible formatting characters.")
                                        .font(.caption)
                                }
                                Button("Send once to Google Gemini 3.5 Flash-Lite") {
                                    hints.send(toGoogleWithConsent: session)
                                }
                                .disabled(!WrittenHint.validQuestion(hints.question))
                            } else {
                                ProgressView("Waiting for a written hint…")
                            }
                        }
                        Button(hints.request != nil ? "Stop" : (hints.result == nil ? "Cancel" : "Close")) {
                            hints.cancel()
                        }.keyboardShortcut(.cancelAction)
                    }
                    .padding().frame(width: 325)
                    .onDisappear { hints.cancel() }
                }
                .onDisappear { hints.cancel() }
        }
    }
}
