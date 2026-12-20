import SwiftUI

struct LiveCommandPanel<Content: View, Actions: View>: View {
    let maximumHUDSize: CGSize
    @ViewBuilder let content: () -> Content
    @ViewBuilder let actions: () -> Actions

    // The host budgets the whole window, including the unchanged Pip and its gap.
    private static var reservedHeight: CGFloat { 57 + 5 + 4 }
    private static var actionHeight: CGFloat { 43 }

    static func cardSize(for maximumHUDSize: CGSize) -> CGSize {
        CGSize(width: max(1, min(440, maximumHUDSize.width - 6)),
               height: max(1, maximumHUDSize.height - reservedHeight))
    }

    var body: some View {
        let size = Self.cardSize(for: maximumHUDSize)
        let shape = RoundedRectangle(cornerRadius: 16)
        VStack(spacing: 0) {
            let contentSize = CGSize(width: size.width, height: max(1, size.height - Self.actionHeight))
            CommandPanelViewport(limit: contentSize) {
                ViewThatFits(in: .vertical) {
                    paddedContent
                        .fixedSize(horizontal: false, vertical: true)
                    ScrollView {
                        paddedContent
                    }
                    .frame(height: contentSize.height)
                }
            }
            VStack(spacing: 0) {
                Divider()
                actions()
                    .frame(maxHeight: .infinity)
                    .padding(.horizontal, 12)
            }
            .frame(height: Self.actionHeight)
        }
        .frame(width: size.width)
        .background(.regularMaterial, in: shape)
        .overlay { shape.strokeBorder(.primary.opacity(0.13)).allowsHitTesting(false) }
        .clipShape(shape)
        .padding(.horizontal, 3)
        .padding(.bottom, 4)
    }

    private var paddedContent: some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
    }
}

/// Always give ViewThatFits the display budget, even during an unconstrained
/// NSHostingView fitting-size query.
private struct CommandPanelViewport: Layout {
    let limit: CGSize

    private var proposal: ProposedViewSize { ProposedViewSize(limit) }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let height = subviews.first?.sizeThatFits(self.proposal).height ?? 0
        return CGSize(width: limit.width, height: min(height, limit.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: self.proposal)
    }
}

struct LiveCommandTimeline: View {
    @ObservedObject var store: ConversationStore
    let entryID: UUID?
    let activity: (title: String, icon: String)?
    let detail: String?
    let pendingReview: String?
    let openReview: () -> Void

    private var entry: ConversationEntry? {
        guard let entryID else { return nil }
        return store.conversations.lazy.flatMap(\.entries).first { $0.id == entryID }
    }

    var body: some View {
        let message = pendingReview ?? detail ?? entry?.reply
        let heading = activity ?? entry.flatMap { Self.outcomePresentation(for: $0.status) }
        if heading != nil || message != nil || entry?.steps.isEmpty == false {
            VStack(alignment: .leading, spacing: 7) {
                if pendingReview != nil {
                    Button(action: openReview) {
                        Label("Open pending review", systemImage: "checkmark.shield")
                    }
                    .buttonStyle(.bordered)
                } else if let heading {
                    Label(heading.title, systemImage: heading.icon)
                        .font(.callout.weight(.semibold))
                }
                if let message {
                    Text(message).font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let entry, !entry.steps.isEmpty {
                    ForEach(entry.steps, id: \.id) { step in
                        stepRow(step)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 9))
            .accessibilityAddTraits(.updatesFrequently)
        }
    }

    private func stepRow(_ step: ConversationStep) -> some View {
        let presentation = Self.presentation(for: step.verification)
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: presentation.icon)
                .foregroundStyle(step.verification == .verified ? Color.blue : Color.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.title).fontWeight(.semibold)
                Text(step.displaySummary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .accessibilityElement(children: .combine)
    }

    static func outcomePresentation(for status: ConversationEntry.Status) -> (title: String, icon: String)? {
        switch status {
        case .blocked: ("Blocked", "exclamationmark.triangle")
        case .uncertain: ("Uncertain outcome", "questionmark.circle")
        case .running, .completed, .preview, .refused, .failed, .stopped, .interrupted: nil
        }
    }

    static func presentation(for verification: ConversationStep.Verification) -> (title: String, icon: String) {
        switch verification {
        case .pending: ("Pending", "clock")
        case .refused: ("Refused", "hand.raised")
        case .verified: ("Verified", "checkmark.circle")
        case .uncertain: ("Uncertain", "questionmark.circle")
        }
    }
}


/// Keep submission visible even in an inactive nonactivating panel.
struct SubmitGoalStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .padding(.horizontal, 12)
            .frame(minHeight: 28)
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .background(enabled ? Color(red: 0.14, green: 0.36, blue: 0.79) : Color.primary.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 8))
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Rectangle())
    }
}
