import AppKit
import CanopyBrainClient
import SwiftUI

/// The window for a device code, used only when the browser can't return to this Mac.
@MainActor
final class CodexSignIn: ObservableObject {
    @Published private(set) var code: String?
    @Published private(set) var busy = false
    private var task: Task<Void, Error>?
    private var mayOpenPage: @MainActor () -> Bool = { true }

    func run(root: URL, mayOpenPage: @escaping @MainActor () -> Bool) async throws {
        self.mayOpenPage = mayOpenPage
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 350),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Canopy · ChatGPT sign-in"
        panel.isRestorable = false
        panel.sharingType = .none
        panel.hidesOnDeactivate = false
        panel.contentView = NSHostingView(rootView: DeviceView(flow: self))
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        defer {
            panel.orderOut(nil)
            panel.contentView = nil
            code = nil
            task = nil
        }
        let job = Task {
            try await CodexDevice.run(root: root, method: .code) { [weak self] in
                if case .code(let code) = $0 { self?.code = code }
            }
        }
        task = job
        try await withTaskCancellationHandler { try await job.value } onCancel: { job.cancel() }
    }

    /// False while a task or live session runs. The code stays, so the page can be opened afterwards.
    func allowsPage() -> Bool {
        busy = !mayOpenPage()
        return !busy
    }

    private struct DeviceView: View {
        @ObservedObject var flow: CodexSignIn

        var body: some View {
            VStack(spacing: 16) {
                Text("Sign in to ChatGPT for Canopy").font(.title2.bold())
                Text("You may need to enable device code login under Security in ChatGPT settings.")
                if let code = flow.code {
                    Text("Enter this code only at the address below. Never share it.")
                    Text(code).font(.system(size: 28, weight: .semibold, design: .monospaced)).privacySensitive()
                    Link(CodexDevice.page, destination: URL(string: CodexDevice.page)!)
                        .environment(\.openURL, OpenURLAction { _ in flow.allowsPage() ? .systemAction : .discarded })
                    if flow.busy { Text("Finish the current task or live session, then open the page.") }
                } else {
                    ProgressView("Checking Codex…")
                }
                Button("Stop") { flow.task?.cancel() }.keyboardShortcut(.cancelAction)
            }.multilineTextAlignment(.center).padding(24).frame(width: 480, height: 350)
        }
    }
}
