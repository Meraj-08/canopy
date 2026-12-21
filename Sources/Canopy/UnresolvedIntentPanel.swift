import AppKit
import CanopyBrainClient
import SwiftUI

@MainActor
final class UnresolvedIntentPanel: NSObject, NSWindowDelegate {
    private var panel: NSPanel?
    private var reply: ((Bool) -> Void)?

    var isPresenting: Bool { panel != nil }

    func reveal() {
        panel?.orderFrontRegardless()
        panel?.makeKeyAndOrderFront(nil)
    }

    func present(_ review: ExecutionBroker.UnresolvedIntentReview, reply: @escaping (Bool) -> Void) {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 500, height: 365),
                            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        panel.title = "Canopy · Review interrupted Drive"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.sharingType = .none
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: UnresolvedIntentReviewView(items: review.items) { [weak self, weak panel] inspected in
            guard let self, let panel, self.panel === panel, !inspected || panel.isKeyWindow else { return }
            self.finish(inspected)
        })
        self.panel = panel
        self.reply = reply
        panel.center()
        reveal()
    }

    func cancel() {
        finish(false)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === panel else { return }
        finish(false)
    }

    private func finish(_ inspected: Bool) {
        let reply = self.reply
        self.reply = nil
        let panel = self.panel
        self.panel = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        reply?(inspected)
    }
}

private struct UnresolvedIntentReviewView: View {
    private typealias InspectionState = SwiftUI.State<Bool>
    let items: [ExecutionBroker.UnresolvedIntentReview.Item]
    let finish: (Bool) -> Void
    @InspectionState private var inspected = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("A previous Drive request may have changed an app")
                .font(.headline)
            Text("Switch to the affected apps and inspect them yourself before acknowledging. These receipts contain only IDs and command counts. If you can’t identify the affected apps, cancel.")
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(items, id: \.id) { item in
                        VStack(alignment: .leading) {
                            Text(verbatim: item.id.uuidString).font(.caption.monospaced())
                                .textSelection(.enabled)
                            if item.commandCount > 0 {
                                Text("Journaled commands: \(item.commandCount)")
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 90)
            Toggle("I manually inspected the affected apps and acknowledge the effects are uncertain.", isOn: $inspected)
            Text("Acknowledging lets you submit a new request. The interrupted request stays in history as unresolved.")
                .font(.caption)
            HStack {
                Button("Cancel") { finish(false) }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Acknowledge uncertainty") { finish(inspected) }
                    .disabled(!inspected)
            }
        }.padding(20).frame(width: 500, height: 365)
    }
}
