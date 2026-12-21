import AppKit
#if canImport(CanopyBrainClient)
import CanopyBrainClient
#endif
import SwiftUI

/// Keep keyboard focus on the editor. A modal alert could change the very
/// selection the user is being asked to approve.
@MainActor
final class EditReviewPanel {
    private var panel: NSPanel?
    var windowNumber: Int? { panel?.windowNumber }
    private var expiry: Task<Void, Never>?

    func reveal() {
        // Redisplay the same review without renewing its deadline or moving focus.
        panel?.orderFrontRegardless()
    }

    func dismiss() {
        expiry?.cancel()
        expiry = nil
        panel?.orderOut(nil)
        panel = nil
    }

    func present(_ request: EditReview, reply: @escaping @MainActor (Bool) -> Void) {
        present(title: "Canopy · Review an edit", reply: reply) { finish in
            EditReviewView(request: request, finish: finish)
        }
    }

    func presentLesson(document: String, step: String, effect: String, switchMode: Bool,
                       appName: String = "Photoshop", reply: @escaping @MainActor (Bool) -> Void) {
        present(title: "Canopy · " + appName, reply: reply) { finish in
            VStack(alignment: .leading, spacing: 14) {
                Text(switchMode ? "Switch from Guide to Drive?" : "Press “\(step)” in \(appName)?")
                    .font(.title3.bold())
                Text(verbatim: document).lineLimit(3).truncationMode(.middle)
                Text(switchMode
                     ? "Live sharing will stop. I’ll check this document again and ask before each press, starting with \(step)."
                     : "Expected result: \(effect). This allows one press only.")
                Spacer()
                HStack {
                    Text("Expires in 30 seconds").font(.caption)
                    Spacer()
                    Button("Decline") { finish(false) }
                    Button(switchMode ? "Switch to Drive" : "Allow once") { finish(true) }
                        .buttonStyle(.borderedProminent)
                }
            }.padding(20).frame(width: 460, height: 335)
        }
    }

    func presentGoal(_ text: String, mode: BrainExecutionMode, reply: @escaping @MainActor (Bool) -> Void) {
        present(title: "Canopy · Paired client request", reply: reply) { finish in
            VStack(alignment: .leading, spacing: 12) {
                Text("Run this request in \(mode.rawValue) mode?").font(.title3.bold())
                ScrollView {
                    Text(verbatim: text).font(.body.monospaced())
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack {
                    Text("Expires in 30 seconds").font(.caption)
                    Spacer()
                    Button("Decline") { finish(false) }
                    Button("Run once") { finish(true) }.buttonStyle(.borderedProminent)
                }
            }.padding(20).frame(width: 460, height: 335)
        }
    }

    private func present<Content: View>(title: String, reply: @escaping @MainActor (Bool) -> Void,
                                       content: (@escaping @MainActor (Bool) -> Void) -> Content) {
        dismiss()
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 335),
            styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.title = title
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.level = .floating
        panel.sharingType = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let finish: @MainActor (Bool) -> Void = { [weak self, weak panel] approved in
            guard let self, let panel, self.panel === panel else { return }
            self.dismiss()
            reply(approved)
        }
        panel.contentView = NSHostingView(rootView: content(finish))
        self.panel = panel
        panel.center()
        panel.orderFrontRegardless()
        expiry = Task {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled else { return }
            finish(false)
        }
    }
}

private struct EditReviewView: View {
    let request: EditReview
    let finish: @MainActor (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(request.command.kind == "type" ? "Insert text at the selection?" : "Replace the entire field?")
                .font(.title3.bold())
            Text(verbatim: request.targetApp + " · " + request.mode.rawValue)
                .font(.headline)
            Text(verbatim: "Field #\(request.editorRef) · \(request.editorRole) · \(request.editorLabel)")
                .lineLimit(2)
            ScrollView {
                Text(verbatim: request.text)
                    .font(.body.monospaced())
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(maxHeight: .infinity)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 8))
            HStack {
                Text("Expires in 30 seconds").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Decline") { finish(false) }
                Button("Approve once") { finish(true) }.buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 460, height: 335)
    }
}
