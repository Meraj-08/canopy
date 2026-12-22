import SwiftUI

// Keep smaller text legible even when the desktop is opposite to the panel appearance.
extension Color {
    static func commandDetail(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? .white.opacity(0.94) : .black.opacity(0.82)
    }
}

struct LiveCommandPanel<Content: View, Actions: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    let maximumHUDSize: CGSize
    @ViewBuilder let content: () -> Content
    @ViewBuilder let actions: () -> Actions

    // The host budgets the whole window, including the unchanged Pip and its gap.
    private static var reservedHeight: CGFloat { 57 + 5 + 4 }
    private static var composerBudget: CGFloat { 72 }

    static func cardSize(for maximumHUDSize: CGSize) -> CGSize {
        CGSize(width: max(1, min(440, maximumHUDSize.width - 6)),
               height: max(1, maximumHUDSize.height - reservedHeight))
    }

    static func surface(for scheme: ColorScheme, reduceTransparency: Bool) -> Color {
        let tint = scheme == .dark
            ? Color(red: 23.0 / 255, green: 23.0 / 255, blue: 25.0 / 255)
            : Color(nsColor: .windowBackgroundColor)
        return tint.opacity(reduceTransparency ? 1 : 0.70)
    }

    var body: some View {
        let size = Self.cardSize(for: maximumHUDSize)
        let shape = RoundedRectangle(cornerRadius: 21)
        VStack(spacing: 0) {
            let contentSize = CGSize(width: size.width, height: max(1, size.height - Self.composerBudget))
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
            actions()
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
        }
        .frame(width: size.width)
        .background(Self.surface(for: colorScheme, reduceTransparency: reduceTransparency), in: shape)
        .overlay { shape.strokeBorder(.primary.opacity(0.13)).allowsHitTesting(false) }
        .clipShape(shape)
        .padding(.horizontal, 3)
        .padding(.bottom, 4)
    }

    private var paddedContent: some View {
        VStack(alignment: .leading, spacing: 5, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.top, 4)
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

struct LiveCommandStatus: View {
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var store: ConversationStore
    let entryID: UUID?
    let running: Bool
    let request: String?
    let activity: String?
    let detail: String?
    let pendingReview: String?
    let showsDetails: Bool

    private var entry: ConversationEntry? {
        guard let entryID else { return nil }
        return store.conversations.lazy.flatMap(\.entries).first { $0.id == entryID }
    }

    var body: some View {
        let entry = entry
        let fallback = entry.flatMap { Self.outcomePresentation(for: $0.status) }?.title
        let status = pendingReview ?? detail ?? fallback ?? (running ? activity : nil)
        let reply = running ? nil : entry?.reply
        if status != nil || request != nil || reply != nil || (showsDetails && entry?.steps.isEmpty == false) {
            VStack(alignment: .leading, spacing: 4) {
                if let request {
                    Text(verbatim: request)
                        .font(.callout.weight(.medium))
                        .lineLimit(2)
                        .accessibilityLabel("Current request")
                        .accessibilityValue(request)
                }
                if !running, let fallback, let status, fallback != status {
                    Text(fallback).font(.caption.weight(.semibold))
                }
                if let status {
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(Color.commandDetail(scheme))
                        .lineLimit(running ? 2 : nil)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if let reply, reply != status {
                    Text(verbatim: reply)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                }
                if showsDetails, let entry {
                    ForEach(entry.steps, id: \.id) { step in
                        stepRow(step)
                    }
                }
            }
            .padding(.vertical, 4)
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
        case .sent: ("Sent, not verified", "arrow.up.circle")
        case .running, .completed, .preview, .refused, .failed, .stopped, .interrupted: nil
        }
    }

    static func presentation(for verification: ConversationStep.Verification) -> (title: String, icon: String) {
        switch verification {
        case .pending: ("Pending", "clock")
        case .refused: ("Refused", "hand.raised")
        case .verified: ("Verified", "checkmark.circle")
        case .uncertain: ("Uncertain", "questionmark.circle")
        case .sent: ("Sent, not verified", "arrow.up.circle")
        }
    }
}


/// Explicit styling stays visible in the nonactivating panel.
struct CommandSendStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(enabled ? Color.white : Color.secondary)
            .background(enabled ? Color(red: 0.14, green: 0.36, blue: 0.79)
                                : Color.primary.opacity(0.07), in: Circle())
            .opacity(configuration.isPressed ? 0.8 : 1)
            .contentShape(Circle())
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
