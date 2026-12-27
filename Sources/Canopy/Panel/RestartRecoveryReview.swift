import SwiftUI

struct RestartRecoveryReview: View {
    @ObservedObject var session: LiveSessionController
    var openCommandPanel: (() -> Void)? = nil

    var body: some View {
        if let offer = session.restartRecoveryOffer {
            VStack(alignment: .leading, spacing: 6) {
                Text("Review unfinished work").font(.caption.weight(.semibold))
                Text(openCommandPanel == nil
                     ? "Focus the intended window, then choose a task and review the draft."
                     : "Open the command panel, focus the intended window, then choose a task in the panel.")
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
                                if openCommandPanel == nil {
                                    Button("Review") { session.reviewRestartRecovery(choice.id) }
                                        .accessibilityLabel(Text(verbatim: "Review \(choice.goal)"))
                                }
                            }
                        }
                    }
                }
                .frame(maxHeight: 140)
                HStack {
                    if let openCommandPanel {
                        Button("Open command panel", action: openCommandPanel)
                    }
                    Button("Skip") { session.declineRestartRecovery() }
                }
            }
            .font(.caption)
        }
    }
}
