import CanopyBrainClient
import SwiftUI

/// Words on the left, one control on the right.
///
/// The control keeps its own name for VoiceOver: use `.labelsHidden()` on it
/// instead of an empty label.
struct SettingRow<Control: View>: View {
    private let title: String
    private let detail: String?
    private let symbol: String?
    private let control: Control

    init(_ title: String, detail: String? = nil, symbol: String? = nil, @ViewBuilder control: () -> Control) {
        self.title = title
        self.detail = detail
        self.symbol = symbol
        self.control = control()
    }

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            if let symbol { IconTile(symbol: symbol) }
            RowWords(title: title, detail: detail)
            Spacer(minLength: Theme.Space.m)
            control
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: Theme.Size.row)
    }
}

/// A switch with its words. VoiceOver reads both as one control.
struct ToggleRow: View {
    private let title: String
    private let detail: String?
    @Binding private var isOn: Bool

    init(_ title: String, detail: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.detail = detail
        _isOn = isOn
    }

    var body: some View {
        Toggle(isOn: $isOn) {
            HStack {
                RowWords(title: title, detail: detail)
                Spacer(minLength: Theme.Space.m)
            }
        }
        .toggleStyle(.switch)
        .controlSize(.small)
        .tint(.canopyAccentFill)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(minHeight: Theme.Size.row)
    }
}

/// One of several choices, such as a model. The words select it; the trailing
/// space may hold a separate button.
struct ChoiceRow<Trailing: View>: View {
    private let title: String
    private let detail: String?
    private let tags: [Tag]
    private let isSelected: Bool
    private let select: () -> Void
    private let trailing: Trailing
    @KitState private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, detail: String? = nil, tags: [Tag] = [], isSelected: Bool,
         select: @escaping () -> Void, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.detail = detail
        self.tags = tags
        self.isSelected = isSelected
        self.select = select
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: Theme.Space.m) {
            Button(action: select) {
                HStack(spacing: Theme.Space.m) {
                    RadioMark(isOn: isSelected)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(title).font(.canopyBodyMedium).foregroundStyle(.canopyText)
                            ForEach(Array(tags.enumerated()), id: \.offset) { $0.element }
                        }
                        if let detail {
                            Text(detail).font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 9)
                .frame(minHeight: Theme.Size.modelRow)
                .contentShape(.interaction, .rect)
                .contentShape(.focusEffect, RoundedRectangle(cornerRadius: Theme.Radius.control).inset(by: 3))
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            trailing
        }
        .opacity(isEnabled ? 1 : 0.5)
        .padding(.horizontal, 14)
        .background(isSelected ? .canopyAccentTint : hovering && isEnabled ? .canopyWell : .clear)
        .onHover { hovering = $0 }
    }
}

extension ChoiceRow where Trailing == EmptyView {
    init(_ title: String, detail: String? = nil, tags: [Tag] = [], isSelected: Bool, select: @escaping () -> Void) {
        self.init(title, detail: detail, tags: tags, isSelected: isSelected, select: select) { EmptyView() }
    }
}

/// A name and its value, for approval cards and details.
struct FactRow: View {
    let name: String
    let value: String
    init(_ name: String, _ value: String) { self.name = name; self.value = value }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.l) {
            Text(name).font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
            Spacer(minLength: 0)
            Text(value).font(.canopyBodyMedium).foregroundStyle(.canopyText)
                .multilineTextAlignment(.trailing)
                .textSelection(.enabled)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .accessibilityElement(children: .combine)
    }
}

/// One step of a task. Show only steps that have really been reported.
struct StepRow: View {
    let text: String
    let detail: String?
    let mark: StepMark
    init(_ text: String, detail: String? = nil, mark: StepMark) {
        self.text = text
        self.detail = detail
        self.mark = mark
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Group {
                if mark == .working {
                    BusyRing()
                } else {
                    Image(systemName: mark.symbol).font(.system(size: 13, weight: .medium)).foregroundStyle(mark.ink)
                }
            }
            .frame(width: 16, height: 16)
            .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4.5 }
            VStack(alignment: .leading, spacing: 2) {
                Text(text).font(mark == .working ? .canopyBodyMedium : .canopyBody)
                    .foregroundStyle(mark == .working ? .canopyText : .canopyTextSecondary)
                if let detail {
                    Text(detail).font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([text, detail].compactMap { $0 }.joined(separator: ". "))
        .accessibilityValue(mark.words)
        .accessibilityAddTraits(mark == .working ? .updatesFrequently : [])
    }
}

extension StepMark {
    var words: String {
        switch self {
        case .working: "In progress"
        case .checked: "Done and checked"
        case .sent: "Sent, not checked"
        case .unsure: "May have happened"
        case .skipped: "Skipped"
        case .failed: "Did not work"
        }
    }

    /// Different shapes, so the marks never depend on colour.
    var symbol: String {
        switch self {
        case .working: "circle.dotted"
        case .checked: "checkmark.circle.fill"
        case .sent: "smallcircle.filled.circle"
        case .unsure: "questionmark.circle.fill"
        case .skipped: "minus.circle"
        case .failed: "xmark.circle.fill"
        }
    }

    var ink: Color {
        switch self {
        case .working: .canopyAccent
        case .checked: .canopySuccess
        case .sent, .skipped: .canopyTextSecondary
        case .unsure: .canopyCaution
        case .failed: .canopyDanger
        }
    }
}

/// A symbol in a rounded square, for permissions and features.
struct IconTile: View {
    let symbol: String
    var tone: Tone = .accent

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(tone.ink)
            .frame(width: 34, height: 34)
            .background(tone.tint, in: .rect(cornerRadius: Theme.Radius.control, style: .continuous))
            .accessibilityHidden(true)
    }
}

private struct RowWords: View {
    let title: String
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.canopyBodyMedium).foregroundStyle(.canopyText)
            if let detail {
                Text(detail).font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

private struct RadioMark: View {
    let isOn: Bool

    var body: some View {
        ZStack {
            if isOn {
                Circle().fill(.canopyAccentFill)
                Circle().fill(.canopyOnAccent).frame(width: 6, height: 6)
            } else {
                Circle().fill(.canopySurface)
                Circle().strokeBorder(.canopyControlBorder)
            }
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }
}
