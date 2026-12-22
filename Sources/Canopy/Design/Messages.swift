import SwiftUI

/// A sentence that must be noticed where it matters: who receives what, a
/// missing permission, or an error.
///
/// For an error say what happened, whether anything changed, and one next step.
/// Never pass raw error text.
struct MessageCard<Actions: View>: View {
    private let title: String?
    private let message: String
    private let tone: Tone
    private let symbol: String?
    private let actions: Actions

    init(_ title: String? = nil, message: String, tone: Tone = .accent, symbol: String? = nil,
         @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.message = message
        self.tone = tone
        self.symbol = symbol
        self.actions = actions()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: symbol ?? tone.symbol)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(tone.ink)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                if let title { Text(title).font(.canopyHeadline).foregroundStyle(.canopyText) }
                Text(message).font(.canopyBody)
                    .foregroundStyle(title == nil ? .canopyText : .canopyTextSecondary)
                if Actions.self != EmptyView.self {
                    HStack(spacing: Theme.Space.s) { actions }.padding(.top, Theme.Space.s)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(14)
        .background { shape.fill(.canopySurface).overlay { shape.fill(tone.tint) } }
        .overlay { shape.strokeBorder(tone == .neutral ? .canopyHairline : tone.ink.opacity(0.28)) }
        .accessibilityElement(children: .contain)
    }
}

extension MessageCard where Actions == EmptyView {
    init(_ title: String? = nil, message: String, tone: Tone = .accent, symbol: String? = nil) {
        self.init(title, message: message, tone: tone, symbol: symbol) { EmptyView() }
    }
}

/// Nothing here yet, and what to do about it. Art is usually Pip.
struct EmptyState<Art: View, Actions: View>: View {
    private let title: String
    private let message: String
    private let art: Art
    private let actions: Actions

    init(_ title: String, message: String, @ViewBuilder art: () -> Art, @ViewBuilder actions: () -> Actions) {
        self.title = title
        self.message = message
        self.art = art()
        self.actions = actions()
    }

    var body: some View {
        VStack(spacing: Theme.Space.l) {
            art.accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(title).font(.canopyTitle).foregroundStyle(.canopyText).accessibilityAddTraits(.isHeader)
                Text(message).font(.canopyBody).foregroundStyle(.canopyTextSecondary).lineSpacing(2)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: 340)
            HStack(spacing: Theme.Space.s) { actions }
        }
        .padding(Theme.Space.xxl)
        .frame(maxWidth: .infinity)
    }
}
