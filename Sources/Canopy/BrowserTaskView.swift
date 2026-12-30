import CanopyBrowser
import SwiftUI

@MainActor
private final class BrowserTaskSelection: ObservableObject {
    enum Pane { case video, navigation, forms, chrome }
    @Published var pane = Pane.video
}

/// Presented only from the workspace's explicit Browser lookup action.
struct BrowserTaskView: View {
    @Environment(\.dismiss) private var dismiss

    @ObservedObject var session: LiveSessionController
    let isPrivate: Bool
    let busy: Bool
    @StateObject private var selection = BrowserTaskSelection()

    private var canUseBrowser: Bool {
        !isPrivate && !session.conversations.isPrivate && !busy && session.canRecord && !session.external && session.activeMode == .drive
            && session.preferences.effective.driveConsent && session.grant == nil
    }

    private func formPane(root: URL, generation: Int) -> BrowserFormView? {
        try? BrowserFormView(root: root) {
            session.generation == generation && canUseBrowser
        }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            Button("Done") { dismiss() }
                .keyboardShortcut(.cancelAction)
                .padding([.top, .trailing], 18)
            Picker("Task", selection: $selection.pane) {
                Text("Video lookup").tag(BrowserTaskSelection.Pane.video)
                Text("Navigate").tag(BrowserTaskSelection.Pane.navigation)
                Text("Form").tag(BrowserTaskSelection.Pane.forms)
                Text("Chrome tab").tag(BrowserTaskSelection.Pane.chrome)
            }.pickerStyle(.segmented).padding(.horizontal)
            if selection.pane == .video {
                VideoLookupView()
            } else if !canUseBrowser {
                Text("Browser actions require an idle, non-private Act session with pointer control enabled.").padding()
            } else if selection.pane == .chrome {
                let generation = session.generation
                let scope = session.sharingScope
                let choices = session.sharingChoices
                let choiceRevision = session.sharingGate.choiceRevision
                ChromeTabView(draft: session.draft.reviewingVoice
                    ? .reviewedTranscript(session.draft.text) : .text(session.draft.text),
                    chartAllowed: {
                        session.sharingGate.choiceRevision == choiceRevision &&
                            session.sharingScope == scope && session.sharingChoices == choices
                    }) {
                    session.generation == generation && canUseBrowser && selection.pane == .chrome
                }.id(generation)
            } else if selection.pane == .navigation {
                let generation = session.generation
                BrowserWorkflowView(draft: session.draft.text, reviewedTranscript: session.draft.reviewingVoice) {
                    session.generation == generation && canUseBrowser && selection.pane == .navigation
                }.id(generation)
            } else if let root = LiveSessionController.locateRepoRoot(),
                      let pane = formPane(root: root, generation: session.generation) {
                pane.id(session.generation)
            } else {
                Text("The local form planner is unavailable.").padding()
            }
        }
    }
}
