import CanopyBrowser
import SwiftUI

@MainActor
private final class BrowserTaskSelection: ObservableObject {
    @Published var forms = false
}

/// Presented only from the workspace's explicit Browser lookup action.
struct BrowserTaskView: View {
    @Environment(\.dismiss) private var dismiss

    @ObservedObject var session: LiveSessionController
    let isPrivate: Bool
    let busy: Bool
    @StateObject private var selection = BrowserTaskSelection()

    private var canUseForms: Bool {
        !isPrivate && !session.conversations.isPrivate && !busy && session.canRecord && !session.external && session.activeMode == .drive
            && session.preferences.effective.driveConsent && session.grant == nil
    }

    private func formPane(root: URL, generation: Int) -> BrowserFormView? {
        try? BrowserFormView(root: root) {
            session.generation == generation && canUseForms
        }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .padding([.top, .trailing], 18)
            Picker("Task", selection: $selection.forms) {
                Text("Video lookup").tag(false)
                Text("Form").tag(true)
            }.pickerStyle(.segmented).padding(.horizontal)
            if !selection.forms {
                VideoLookupView()
            } else if !canUseForms {
                Text("Forms require an idle, non-private Act session with pointer control enabled.").padding()
            } else if let root = LiveSessionController.locateRepoRoot(),
                      let pane = formPane(root: root, generation: session.generation) {
                pane.id(session.generation)
            } else {
                Text("The local form planner is unavailable.").padding()
            }
        }
    }
}
