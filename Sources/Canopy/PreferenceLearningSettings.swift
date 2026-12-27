import SwiftUI

struct PreferenceLearningSettings: View {
    @ObservedObject var learning: PreferenceLearning
    @ObservedObject var notes: AppNotes
    @ObservedObject var conversations: ConversationStore
    @Binding var message: String
    let editingNote: Bool

    var body: some View {
        CardSection {
            ToggleRow("Suggest window preferences in this chat",
                      detail: "After two matching typed Act requests, like “Move TextEdit left”, Pip can suggest a note here. Switching chats, going private or turning this off clears suggestions. Saved notes stay until you remove them.",
                      isOn: Binding(get: { learning.enabled }, set: {
                          learning.setEnabled($0, in: conversations)
                          message = ""
                      }))
            if let review = learning.suggestion(in: conversations, notes: notes) {
                RowDivider()
                VStack(alignment: .leading, spacing: Theme.Space.s) {
                    Text("Two verified moves in \(review.name)").font(.canopyBodyMedium)
                    Text(verbatim: review.text)
                    Text("Saving adds this note to \(review.name) across chats. It gives Pip no permission to act.")
                        .font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                    if editingNote {
                        Text("Finish editing or clear your draft before saving this suggestion.")
                            .font(.canopyCallout)
                    }
                    HStack {
                        Button("Save app note") {
                            do {
                                try notes.savePreference(review, in: conversations)
                                message = ""
                            } catch { message = error.localizedDescription }
                        }
                        .disabled(editingNote)
                        Button("Decline") {
                            learning.decline(review)
                            message = ""
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14).padding(.vertical, 10)
            }
        }
    }
}
