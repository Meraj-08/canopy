import SwiftUI

extension View {
    /// A flat card on a window background.
    func canopyCard(radius: CGFloat = Theme.Radius.card) -> some View {
        modifier(CardSurface(radius: radius))
    }

    /// The glass behind the command panel and approval cards. Turns solid with
    /// Reduce Transparency or Increase Contrast.
    /// - Parameter shadow: leave off when the window draws its own shadow.
    func canopyPanelSurface(radius: CGFloat = Theme.Radius.panel, shadow: Bool = false) -> some View {
        modifier(PanelSurface(radius: radius, shadow: shadow))
    }

    /// A recessed area inside a card, for exact text or a picture.
    func canopyWell(radius: CGFloat = Theme.Radius.control) -> some View {
        background(.canopyWell, in: .rect(cornerRadius: radius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.canopyHairline)
            }
    }
}

private struct CardSurface: ViewModifier {
    let radius: CGFloat
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        content
            .clipShape(shape)
            .background {
                shape.fill(.canopySurface)
                    .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.05), radius: 1, y: 1)
            }
            .overlay { shape.strokeBorder(.canopyHairline).allowsHitTesting(false) }
    }
}

private struct PanelSurface: ViewModifier {
    let radius: CGFloat
    let shadow: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let dark = scheme == .dark
        content
            .clipShape(shape)
            .background {
                ZStack {
                    if reduceTransparency {
                        shape.fill(.canopySurface)
                    } else {
                        shape.fill(.regularMaterial)
                        shape.fill(.canopyPanel)
                    }
                }
                .compositingGroup()
                .shadow(color: .black.opacity(shadow ? (dark ? 0.32 : 0.06) : 0), radius: 4, y: 2)
                .shadow(color: .black.opacity(shadow ? (dark ? 0.50 : 0.16) : 0), radius: 22, y: 16)
            }
            .overlay {
                // The light catches the top edge only, inside the border.
                if !reduceTransparency {
                    shape.inset(by: 1).strokeBorder(
                        LinearGradient(colors: [.canopySpecular, .canopySpecular.opacity(0)],
                                       startPoint: .top, endPoint: .init(x: 0.5, y: 0.12)))
                        .allowsHitTesting(false)
                }
            }
            .overlay { shape.strokeBorder(.canopyBorder).allowsHitTesting(false) }
    }
}

/// A titled group of rows, as in System Settings.
///
///     CardSection("On this Mac") {
///         ToggleRow("Sounds", isOn: $sounds)
///         RowDivider()
///         SettingRow("Shortcut") { Picker(…) }
///     }
struct CardSection<Content: View>: View {
    private let title: String?
    private let note: String?
    private let footer: String?
    private let content: Content

    init(_ title: String? = nil, note: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.note = note
        self.footer = footer
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            if title != nil || note != nil {
                HStack(alignment: .firstTextBaseline) {
                    if let title {
                        Text(title).font(.canopyHeadline).foregroundStyle(.canopyText)
                            .accessibilityAddTraits(.isHeader)
                    }
                    Spacer(minLength: Theme.Space.s)
                    if let note { Text(note).font(.canopyCallout).foregroundStyle(.canopyTextTertiary) }
                }
                .padding(.horizontal, 2)
            }
            VStack(spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
                .canopyCard()
            if let footer {
                Text(footer).font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
    }
}

/// The line between two rows of a card.
struct RowDivider: View {
    var inset: CGFloat = 14

    var body: some View {
        Rectangle().fill(.canopyHairline).frame(height: 1).padding(.leading, inset)
            .accessibilityHidden(true)
    }
}
