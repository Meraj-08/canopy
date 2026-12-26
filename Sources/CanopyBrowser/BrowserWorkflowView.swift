import SwiftUI

/// Retained for legacy static-snapshot workflow regression tests.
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

/// Live state backing the production interactive isolated-WebKit workflow view.
@MainActor
final class InteractiveBrowserState: ObservableObject {
    @Published var controller: BrowserController
    @Published var command = ""
    @Published var outcome = ""
    @Published var operation: Task<Void, Never>?
    @Published var review: (BrowserActionReview, CheckedContinuation<Bool, Never>)?

    private(set) var adapter: BrowserPlanningAdapter

    init(fixtureOrigin: URL? = nil, formRulesRoot: URL? = nil) {
        let ctrl = BrowserController(fixtureOrigin: fixtureOrigin)
        self.controller = ctrl
        self.adapter = (try? BrowserPlanningAdapter(controller: ctrl, formRulesRoot: formRulesRoot))
            ?? (try! BrowserPlanningAdapter(controller: ctrl))
    }

    func decide(_ approved: Bool) {
        let reply = review?.1
        review = nil
        reply?.resume(returning: approved)
    }

    func failed(_ error: Error, on source: BrowserController) {
        guard controller === source else { return }
        if source.stopped {
            let fresh = BrowserController()
            controller = fresh
            adapter = try! BrowserPlanningAdapter(controller: fresh)
        }
        outcome = (error as? BrowserControllerError)?.localizedDescription
            ?? (error as? DOMFormError)?.localizedDescription
            ?? (error as? NamedLinkError)?.localizedDescription
            ?? (error as? WebTaskError)?.localizedDescription
            ?? "Browser step could not be verified."
    }

    func clear() {
        operation?.cancel()
        operation = nil
        decide(false)
        controller.stop()
        let fresh = BrowserController()
        controller = fresh
        adapter = try! BrowserPlanningAdapter(controller: fresh)
        command = ""
        outcome = ""
    }
}

public struct BrowserWorkflowView: View {
    @StateObject private var state = InteractiveBrowserState()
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
                Text("Isolated interactive WebKit · Origin-locked · Approval per action").bold()
                Spacer()
                Button("Stop and clear") { state.clear() }
            }
            WebSurface(view: state.controller.view).id(ObjectIdentifier(state.controller))
                .frame(minHeight: 220).allowsHitTesting(false).disabled(true).accessibilityHidden(true)
            if let review = state.review?.0 {
                reviewCard(review)
            } else if state.operation != nil {
                ProgressView()
            } else {
                Text("Try open https://…, search \"…\", click \"…\", fill \"City\" with \"Pune\", check \"…\", follow result \"…\", read status, go back, or zoom in/out. Clear to change sites.")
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
            ScrollView { Text(verbatim: state.outcome).textSelection(.enabled) }.frame(maxHeight: 108)
        }
        .textFieldStyle(.roundedBorder).padding(20).frame(minWidth: 620, minHeight: 560)
        .onDisappear { state.clear() }
    }

    @ViewBuilder
    private func reviewCard(_ review: BrowserActionReview) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Approve one browser action on \(review.origin)?").bold()
            Text(verbatim: review.summary)
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    if let url = review.destinationURL {
                        Text("Destination").bold()
                        Text(verbatim: url.absoluteString).font(.body.monospaced()).textSelection(.enabled)
                    }
                    if let query = review.literalQuery {
                        Text("Search query").bold()
                        Text(verbatim: "“\(query)”").font(.body.monospaced()).textSelection(.enabled)
                    }
                    if let label = review.controlLabel, review.formChanges.isEmpty, review.destinationURL == nil, review.literalQuery == nil {
                        Text("Control").bold()
                        Text(verbatim: [review.controlGroup, label].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " / "))
                    }
                    ForEach(Array(review.formChanges.enumerated()), id: \.offset) { _, change in
                        Text([change.group, change.label].filter { !$0.isEmpty }.joined(separator: " / ")).bold()
                        Text(verbatim: (change.replaces ? "Replace with: " : "Set to: ") + literal(change.value))
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 112)
            HStack {
                Button("Decline") { state.decide(false) }
                Button("Approve once") { state.decide(allowed()) }
            }
        }
    }

    private func literal(_ value: DOMFormEntry.Value) -> String {
        switch value {
        case .text(let text), .option(let text): return "“" + text + "”"
        case .checked(let on): return on ? "Checked" : "Unchecked"
        }
    }

    private func run(_ input: BrowserUserInput) {
        guard allowed(), state.operation == nil else { return }
        state.outcome = ""
        state.command = ""
        let controller = state.controller
        let adapter = state.adapter
        state.operation = Task { @MainActor in
            defer { if !Task.isCancelled { state.operation = nil } }
            do {
                let result = try await adapter.execute(input, authorized: allowed) { review in
                    guard allowed(), !Task.isCancelled else { return false }
                    return await withCheckedContinuation { state.review = (review, $0) }
                }
                if !Task.isCancelled { state.outcome = result.summary }
            } catch {
                if !Task.isCancelled { state.failed(error, on: controller) }
            }
        }
    }
}
