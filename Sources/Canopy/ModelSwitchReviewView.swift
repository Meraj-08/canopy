import SwiftUI

struct ModelSwitchReviewView: View {
    @ObservedObject var session: LiveSessionController
    @ObservedObject private var draft: GoalDraft
    @ObservedObject private var store: ConversationStore

    init(session: LiveSessionController) {
        self.session = session
        draft = session.draft
        store = session.conversations
    }

    var body: some View {
        if let notice = session.modelSwitchNotice {
            HStack {
                Text(verbatim: notice).font(.caption)
                Button("Dismiss") { session.dismissModelSwitch() }
            }
        } else if let review = session.modelSwitchReview {
            DisclosureGroup("Review last request for \(review.recipient)") {
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView {
                        Text(verbatim: review.request)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 100)
                    Text("Only the text above will be sent. Pip won’t share a window or take actions.")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack {
                        Button("Send to \(review.recipient)") { session.sendModelSwitchReview(review) }
                        Button("Dismiss") { session.dismissModelSwitch() }
                    }
                }
            }
        }
    }
}
