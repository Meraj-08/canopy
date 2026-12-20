import AppKit
import SwiftUI

@MainActor
private final class AppNotesReviewEditor: ObservableObject {
    @Published var activeBundle: String?
    @Published var review: AppNotes.Review?
    @Published var selected: Set<UUID> = []
}

struct AppNotesReviewView: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject var notes: AppNotes
    @ObservedObject var conversations: ConversationStore
    @ObservedObject var draft: GoalDraft
    @StateObject private var editor = AppNotesReviewEditor()

    var body: some View {
        Group {
            if !conversations.isPrivate, session.activeMode == .dryRun, session.canSubmitDraft,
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
        .onAppear(perform: updateApp)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)) { _ in
            updateApp()
        }
        .onChange(of: notes.library) { _, _ in reset() }
        .onChange(of: draft.text) { _, _ in reset() }
        .onChange(of: session.canSubmitDraft) { _, _ in reset() }
        .onChange(of: session.activeMode) { _, _ in reset() }
        .onChange(of: conversations.isPrivate) { _, _ in reset() }
    }

    private func reviewEditor(_ review: AppNotes.Review, appName: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(verbatim: "App notes for \(appName)").bold()
            Text(verbatim: review.target.bundle).foregroundStyle(.secondary)
            Text("Select notes to include with the goal shown below. Your planner, including any allowed cloud fallback, can receive them. Canopy keeps the goal in history and shows the preview reply here without saving it.")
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
                Button("Cancel", action: reset)
                Spacer()
                Button("Send preview with selected notes") {
                    session.submitDraftWithAppNotes(review, selected: editor.selected)
                    reset()
                }
                .disabled(editor.selected.isEmpty)
            }
        }
        .font(.caption)
    }

    private func updateApp() {
        let app = NSWorkspace.shared.frontmostApplication
        editor.activeBundle = app?.isActive == true ? app?.bundleIdentifier : nil
        reset()
    }

    private func reset() {
        editor.review = nil
        editor.selected = []
    }
}
