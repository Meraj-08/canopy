import AppKit
import SwiftUI

@MainActor
final class AppNotesReviewEditor: ObservableObject {
    @Published var activeBundle: String?
    @Published var review: AppNotes.Review?
    @Published var selected: Set<UUID> = []

    func updateActiveBundle(_ bundle: String?) {
        guard activeBundle != bundle else { return }
        activeBundle = bundle
        reset()
    }

    func reset() {
        review = nil
        selected = []
    }
}

struct AppNotesReviewView: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var notes: AppNotes
    @ObservedObject var conversations: ConversationStore
    @ObservedObject var draft: GoalDraft
    @ObservedObject var editor: AppNotesReviewEditor

    var body: some View {
        Group {
            if !conversations.isPrivate, session.canSubmitDraft,
               let library = notes.library, library.enabled, library.bundle == editor.activeBundle {
                if let review = editor.review {
                    reviewEditor(review, appName: library.name)
                } else {
                    Button("Review app notes…") {
                        editor.review = session.reviewAppNotes()
                        if editor.review == nil {
                            draft.notice = "Focus one accessible window in the app to review its notes."
                        }
                    }
                    .buttonStyle(.link)
                }
            }
        }
    }

    private func reviewEditor(_ review: AppNotes.Review, appName: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: "App notes for \(appName)").bold()
            Text(verbatim: review.target.bundle).foregroundStyle(.secondary)
            Text("Select notes to include with the request below. Pip will only reply. Nothing on your Mac will change. Your planner, including any allowed cloud fallback, can receive them. Canopy keeps the goal in history and shows the preview reply here without saving it.")
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(review.notes) { note in
                        Toggle(isOn: Binding(
                            get: { editor.selected.contains(note.id) },
                            set: { if $0 { editor.selected.insert(note.id) } else { editor.selected.remove(note.id) } }
                        )) { Text(verbatim: note.text) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 120)
            HStack {
                Button("Cancel", action: editor.reset)
                Spacer()
                Button("Send preview with selected notes") {
                    session.submitDraftWithAppNotes(review, selected: editor.selected)
                    editor.reset()
                }
                .disabled(editor.selected.isEmpty)
            }
        }
        .font(.caption)
    }
}
