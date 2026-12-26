import SwiftUI

@MainActor
private final class ChromeTabState: ObservableObject {
    @Published var text = ""
    @Published var code: String?
    @Published var outcome = ""
    private var channel: ChromeChannel?

    func start(_ input: BrowserUserInput, allowed: @escaping @MainActor () -> Bool) {
        guard allowed(), channel == nil else { return }
        guard let request = ChromeRequest(input) else {
            outcome = "Enter one supported instruction without sensitive or consequential content."
            return
        }
        let exchange = ChromeExchange(request: request, authorized: allowed)
        do {
            channel = try ChromeChannel(exchange) { [weak self] result in
                self?.channel = nil
                self?.code = nil
                self?.outcome = result
            }
            code = exchange.code
            outcome = ""
            text = ""
        } catch {
            outcome = "Could not start a private Chrome connection."
        }
    }

    func clear() {
        channel?.stop()
        text = ""
        outcome = ""
    }
}

public struct ChromeTabView: View {
    @StateObject private var state = ChromeTabState()
    private let draft: BrowserUserInput
    private let allowed: @MainActor () -> Bool

    public init(draft: BrowserUserInput, allowed: @escaping @MainActor () -> Bool) {
        self.draft = draft
        self.allowed = allowed
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Google Chrome · One tab").font(.headline)
                Spacer()
                Button("Stop and clear") { state.clear() }
            }
            Text("Requires the Canopy tab extension and native host. Use a normal Chrome window with public HTTPS content. Close the popup to cancel. Stop cannot undo an action already sent.")
            if let code = state.code {
                Text("In the intended tab, open Canopy tab from Chrome’s toolbar. Enter this one-use code within 90 seconds. Check the window, address and action before approving.")
                Text(verbatim: code).font(.title.monospaced()).privacySensitive()
            } else {
                Text("Try “read this page”, “scroll to \"Schedule\"” or “follow link \"Getting started\"”. Only simple documentation links on the same site are supported.")
                HStack {
                    TextField("One Chrome instruction", text: $state.text)
                    Button("Pair with Chrome") { state.start(.text(state.text), allowed: allowed) }
                        .disabled(state.text.isEmpty)
                }
                if !draft.rawText.isEmpty {
                    ScrollView { Text(verbatim: draft.rawText) }.frame(maxHeight: 72)
                    Button("Pair using workspace draft") { state.start(draft, allowed: allowed) }
                }
                ScrollView { Text(verbatim: state.outcome).textSelection(.enabled) }
            }
            Spacer()
        }
        .textFieldStyle(.roundedBorder).padding(20).frame(minWidth: 620, minHeight: 460)
        .onDisappear { state.clear() }
    }
}
