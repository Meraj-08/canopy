import SwiftUI
import WebKit

@MainActor
private final class BrowserFormState: ObservableObject {
    @Published var address = ""
    @Published var opened: URL?
    @Published var command = ""
    @Published var status = ""
    @Published var operation: Task<Void, Never>?
    @Published var pending: (DOMFormReview, CheckedContinuation<Bool, Never>)?
}

/// A single disposable WebKit target. No speech, history or model transport.
public struct BrowserFormView: View {
    private let planner: DOMFormPlanner
    private let allowed: @MainActor () -> Bool
    @StateObject private var page = makePage()
    @StateObject private var form = BrowserFormState()

    private static func makePage() -> BrowserPage { BrowserPage(.form) }

    public init(root: URL, allowed: @escaping @MainActor () -> Bool) throws {
        planner = try DOMFormPlanner(root: root)
        self.allowed = allowed
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Open a public HTTPS form. The site can receive changes immediately. Keep passwords, codes and payment details out of this pane.")
            HStack {
                TextField("HTTPS address", text: $form.address).disabled(form.opened != nil)
                Button("Open") {
                    guard allowed(), let url = WebTarget.form.destination(form.address) else { return }
                    form.opened = url
                    page.open(url)
                }.disabled(form.opened != nil || WebTarget.form.destination(form.address) == nil)
                Button("Stop and clear", action: stop)
            }
            if let view = page.page {
                WebSurface(view: view).frame(minHeight: 220).disabled(true)
                    .allowsHitTesting(false).accessibilityHidden(true)
                if let (review, _) = form.pending, let change = review.changes.first {
                    Text("Review one change on " + review.origin).bold()
                    ScrollView {
                        VStack(alignment: .leading) {
                            Text("Field from page").bold()
                            Text(verbatim: [change.group, change.label].filter { !$0.isEmpty }.joined(separator: " / "))
                            Text(change.replaces ? "Replace existing value with" : "New value").bold()
                            Text(verbatim: literal(change.value)).font(.body.monospaced())
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: 128)
                    HStack {
                        Button("Decline") { decide(false) }
                        Button("Approve once") { decide(allowed()) }
                    }
                } else {
                    Text("Try read the form, fill \"City\" with \"Pune\", check \"News\" or choose \"India\" for \"Country\".")
                    HStack {
                        TextField("One form instruction", text: $form.command)
                        Button("Run", action: run).disabled(form.command.isEmpty)
                    }.disabled(page.loading || page.error != nil || form.operation != nil)
                }
            }
            if page.loading { ProgressView() }
            if let error = page.error { Text(error) }
            if !form.status.isEmpty {
                ScrollView { Text(verbatim: form.status).textSelection(.enabled) }.frame(maxHeight: 100)
            }
        }
        .textFieldStyle(.roundedBorder).padding(20).frame(minWidth: 570, minHeight: 510)
        .onDisappear(perform: stop)
    }

    private func literal(_ value: DOMFormEntry.Value) -> String {
        switch value {
        case .text(let text), .option(let text): return "“" + text + "”"
        case .checked(let on): return on ? "Checked" : "Unchecked"
        }
    }

    private func run() {
        guard allowed(), let opened = form.opened, form.operation == nil else { return }
        let request = form.command
        form.command = ""
        form.status = ""
        form.operation = Task { @MainActor in
            defer { if !Task.isCancelled { form.operation = nil } }
            do {
                let result = try await planner.execute(request, on: page, expectedURL: opened, authorized: allowed) { review in
                    guard allowed(), !Task.isCancelled else { return false }
                    return await withCheckedContinuation { form.pending = (review, $0) }
                }
                if !Task.isCancelled { form.status = result }
            } catch {
                if !Task.isCancelled { form.status = (error as? DOMFormError)?.localizedDescription ?? "Form task stopped." }
            }
        }
    }

    private func decide(_ approved: Bool) {
        let reply = form.pending?.1
        form.pending = nil
        reply?.resume(returning: approved)
    }

    private func stop() {
        form.operation?.cancel()
        form.operation = nil
        decide(false)
        page.reset()
        form.opened = nil
        form.address = ""
        form.command = ""
        form.status = ""
    }
}
