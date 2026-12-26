import SwiftUI

@MainActor
final class BrowserWorkflowState: ObservableObject {
    @Published var bridge = BrowserWorkflowBridge()
    @Published var command = ""
    @Published var outcome = ""
    @Published var operation: Task<Void, Never>?
    @Published var review: (URL, CheckedContinuation<Bool, Never>)?

    func decide(_ approved: Bool) {
        let reply = review?.1
        review = nil
        reply?.resume(returning: approved)
    }

    func failed(_ error: Error, on source: BrowserWorkflowBridge) {
        guard bridge === source else { return }
        if source.stopped { bridge = BrowserWorkflowBridge() }
        outcome = (error as? NamedLinkError)?.localizedDescription
            ?? (error as? WebTaskError)?.localizedDescription
            ?? "Browser step could not be verified."
    }

    func clear() {
        operation?.cancel()
        operation = nil
        decide(false)
        bridge.stop()
        bridge = BrowserWorkflowBridge()
        command = ""
        outcome = ""
    }
}

public struct BrowserWorkflowView: View {
    @StateObject private var state = BrowserWorkflowState()
    private let draft: String
    private let reviewedTranscript: Bool
    private let allowed: @MainActor () -> Bool

    public init(draft: String, reviewedTranscript: Bool, allowed: @escaping @MainActor () -> Bool) {
        self.draft = draft
        self.reviewedTranscript = reviewedTranscript
        self.allowed = allowed
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Read-only HTML snapshot · Scripts and external resources blocked").bold()
                Spacer()
                Button("Stop and clear") { state.clear() }
            }
            WebSurface(view: state.bridge.view).id(ObjectIdentifier(state.bridge))
                .frame(minHeight: 220).allowsHitTesting(false).disabled(true).accessibilityHidden(true)
            if let url = state.review?.0 {
                Text("Send one GET to this address? The site receives the full path and query. Decline sensitive or consequential requests.")
                ScrollView { Text(verbatim: url.absoluteString).font(.body.monospaced()).textSelection(.enabled) }
                    .frame(height: 76)
                HStack {
                    Button("Decline") { state.decide(false) }
                    Button("Approve once") { state.decide(allowed()) }
                }
            } else if state.operation != nil {
                ProgressView()
            } else {
                Text("Try open https://…, search \"trains\", follow result \"Metro\", scroll to \"Times\", go back, zoom in/out or read page. Clear to change sites.")
                HStack {
                    TextField("One browser instruction", text: $state.command)
                    Button("Run") { run(.text(state.command)) }.disabled(state.command.isEmpty)
                }
                if !draft.isEmpty {
                    HStack {
                        ScrollView { Text(verbatim: draft) }.frame(maxHeight: 72)
                        Spacer()
                        Button(reviewedTranscript ? "Run reviewed transcript" : "Run workspace draft") {
                            run(reviewedTranscript ? .reviewedTranscript(draft) : .text(draft))
                        }
                    }
                }
            }
            ScrollView { Text(verbatim: state.outcome).textSelection(.enabled) }.frame(maxHeight: 96)
        }
        .textFieldStyle(.roundedBorder).padding(20).frame(minWidth: 600, minHeight: 540)
        .onDisappear { state.clear() }
    }

    private func run(_ input: BrowserInstruction) {
        guard allowed(), state.operation == nil else { return }
        state.outcome = ""
        state.command = ""
        let bridge = state.bridge
        state.operation = Task { @MainActor in
            defer { if !Task.isCancelled { state.operation = nil } }
            do {
                let result = try await bridge.execute(input, authorized: allowed) { url in
                    guard allowed(), !Task.isCancelled else { return false }
                    return await withCheckedContinuation { state.review = (url, $0) }
                }
                if !Task.isCancelled { state.outcome = result }
            } catch {
                if !Task.isCancelled { state.failed(error, on: bridge) }
            }
        }
    }
}
