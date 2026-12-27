import SwiftUI

struct RestartRecoveryReview: View {
    @ObservedObject var session: LiveSessionController

    var body: some View {
        if let offer = session.restartRecoveryOffer {
            VStack(alignment: .leading, spacing: 6) {
                Text("Review unfinished work").font(.caption.weight(.semibold))
                Text("Choose a task, then check the current window and review the remaining work in the draft.")
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(offer.choices) { choice in
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(verbatim: choice.goal).lineLimit(2)
                                    Text("Verified steps: \(choice.verifiedStepCount)").foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Button("Review") { session.reviewRestartRecovery(choice.id) }
                                    .accessibilityLabel(Text(verbatim: "Review \(choice.goal)"))
                            }
                        }
                    }
                }
                .frame(maxHeight: 140)
                Button("Skip") { session.declineRestartRecovery() }
            }
            .font(.caption)
        }
    }
}
