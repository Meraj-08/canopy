import AppKit
import SwiftUI

/// A compact preview within the existing companion panel. Keep the text and
/// scroll identity stable while the producer replaces its snapshot.
package struct ConversationBubble: View {
    private static let verticalPadding: CGFloat = 5
    private static let controlHeight: CGFloat = 26
    private static let rowSpacing: CGFloat = 2

    package static func minimumReadableHeight(for font: NSFont) -> CGFloat {
        let line = NSLayoutManager().defaultLineHeight(for: font).rounded(.up)
        return 2 * verticalPadding + controlHeight + rowSpacing + line
    }

    package let text: String
    package let maximumSize: CGSize
    package let isStreaming: Bool
    package let previewLines: Int?
    package let readingFullAnswer: Bool
    package let open: () -> Void
    package let dismiss: () -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.font) private var replyFont
    @Environment(\.colorSchemeContrast) private var contrast

    package init(text: String, maximumSize: CGSize, isStreaming: Bool = false, previewLines: Int? = nil,
                 readingFullAnswer: Bool = false,
                 open: @escaping () -> Void, dismiss: @escaping () -> Void) {
        self.text = text
        self.maximumSize = maximumSize
        self.isStreaming = isStreaming
        self.previewLines = previewLines
        self.readingFullAnswer = readingFullAnswer
        self.open = open
        self.dismiss = dismiss
    }

    package var body: some View {
        let shape = RoundedRectangle(cornerRadius: 13)
        ConversationBubbleLayout(maximumSize: maximumSize) {
            VStack(alignment: .leading, spacing: Self.rowSpacing) {
                ViewThatFits(in: .vertical) {
                    reply.fixedSize(horizontal: false, vertical: true)
                    ScrollView(.vertical) {
                        reply.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .defaultScrollAnchor(isStreaming ? .bottom : .top)
                }
                HStack(spacing: 4) {
                    Button(action: open) {
                        Image(systemName: readingFullAnswer ? "arrow.down.left" : "arrow.up.right")
                            .frame(width: 28, height: Self.controlHeight)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(readingFullAnswer ? "Collapse answer" : "Expand answer")
                    .help(readingFullAnswer ? "Collapse answer" : "Expand answer")
                    Spacer(minLength: 0)
                    Button(action: dismiss) {
                        Image(systemName: "xmark")
                            .frame(width: 28, height: Self.controlHeight)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Dismiss reply")
                    .help("Dismiss reply")
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.plain)
                .layoutPriority(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, Self.verticalPadding)
        }
        .background {
            if reduceTransparency || contrast == .increased {
                shape.fill(Color(nsColor: .windowBackgroundColor))
            } else {
                shape.fill(.regularMaterial)
            }
        }
        .overlay { shape.strokeBorder(.primary.opacity(0.16)).allowsHitTesting(false) }
        .clipShape(shape)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Canopy reply")
    }

    private var reply: some View {
        Text(verbatim: text)
            .font(replyFont ?? .callout)
            .lineLimit(previewLines)
            .foregroundStyle(.primary)
    }
}

/// Measure the wrapped text at the available width. Pass the capped height
/// back to ViewThatFits so only a reply that needs it gets a scroll view.
private struct ConversationBubbleLayout: Layout {
    let maximumSize: CGSize

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let body = subviews.first else { return .zero }
        let idealWidth = max(112, body.sizeThatFits(.unspecified).width)
        let width = min(idealWidth, proposal.width ?? maximumSize.width, maximumSize.width)
        let size = body.sizeThatFits(ProposedViewSize(width: width, height: nil))
        return CGSize(width: width, height: min(size.height, maximumSize.height, proposal.height ?? maximumSize.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, anchor: .topLeading, proposal: ProposedViewSize(bounds.size))
    }
}
