import SwiftUI

/// What a tag, message or status means. Each has its own symbol, so colour is
/// never the only sign.
enum Tone: CaseIterable, Sendable {
    case neutral, accent, success, caution, danger

    var ink: Color {
        switch self {
        case .neutral: .canopyTextSecondary
        case .accent: .canopyAccentText
        case .success: .canopySuccess
        case .caution: .canopyCaution
        case .danger: .canopyDanger
        }
    }

    var tint: Color {
        switch self {
        case .neutral: .canopyWell
        case .accent: .canopyAccentTint
        case .success: .canopySuccessTint
        case .caution: .canopyCautionTint
        case .danger: .canopyDangerTint
        }
    }

    var symbol: String {
        switch self {
        case .neutral, .accent: "info.circle.fill"
        case .success: "checkmark.circle.fill"
        case .caution: "exclamationmark.triangle.fill"
        case .danger: "exclamationmark.octagon.fill"
        }
    }
}

/// A short status in a pill, such as "Ready" or "Can't be undone".
struct Tag: View {
    let text: String
    let tone: Tone
    let symbol: String?

    /// Success, caution and danger always carry a symbol.
    init(_ text: String, tone: Tone = .neutral, symbol: String? = nil) {
        self.text = text
        self.tone = tone
        switch tone {
        case .neutral, .accent: self.symbol = symbol
        case .success, .caution, .danger: self.symbol = symbol ?? tone.symbol
        }
    }

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 9.5, weight: .semibold)).accessibilityHidden(true)
            }
            Text(text).font(.canopyCaption).lineLimit(1)
        }
        .foregroundStyle(tone.ink)
        .padding(.horizontal, 8)
        .frame(minHeight: 20)
        .background(tone.tint, in: .capsule)
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// Which model Pip uses and where it runs. Opens Settings when clicked.
struct ModelTag: View {
    enum Place: Equatable { case thisMac(model: String), online(model: String, company: String), none }
    let place: Place
    let action: () -> Void
    @KitState private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: symbol).font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(tone == .neutral ? .canopyTextSecondary : tone.ink)
                Text(text).font(.canopyCaption).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(hovering ? .canopyText : .canopyTextSecondary)
            }
            .padding(.horizontal, 8)
            .frame(minHeight: 24)
            .background(hovering ? .canopyHover : .clear, in: .capsule)
            .contentShape([.interaction, .focusEffect], .capsule)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityLabel("Model")
        .accessibilityValue(text)
        .accessibilityHint("Opens model settings")
    }

    private var text: String {
        switch place {
        case .thisMac(let model): "\(model) · on this Mac"
        case .online(let model, let company): "\(model) · \(company)"
        case .none: "No model"
        }
    }

    private var symbol: String {
        switch place {
        case .thisMac: "desktopcomputer"
        case .online: "cloud.fill"
        case .none: "exclamationmark.circle"
        }
    }

    private var tone: Tone {
        switch place {
        case .thisMac: .success
        case .online: .accent
        case .none: .caution
        }
    }
}
