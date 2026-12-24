import SwiftUI

extension ButtonStyle where Self == CanopyButtonStyle {
    /// The one main action of a screen.
    static var canopyPrimary: Self { Self(kind: .primary) }
    static var canopySecondary: Self { Self(kind: .secondary) }
    /// Words only, for Back and Skip.
    static var canopyQuiet: Self { Self(kind: .quiet) }
    /// Deletes something. Ask again before doing it.
    static var canopyDanger: Self { Self(kind: .danger) }
    /// A square button holding one symbol. Give it a `Label`, so it has a name.
    static var canopyIcon: Self { Self(kind: .icon) }
}

/// Sizes follow `.controlSize`: small 22, regular 28, large 34 points high.
/// The focus ring is the one macOS draws, in the colour the user picked.
struct CanopyButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, quiet, danger, stop, icon }
    let kind: Kind

    func makeBody(configuration: Configuration) -> some View {
        Face(kind: kind, configuration: configuration)
    }

    private struct Face: View {
        let kind: Kind
        let configuration: Configuration
        @Environment(\.isEnabled) private var isEnabled
        @Environment(\.controlSize) private var controlSize
        @Environment(\.colorScheme) private var scheme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @KitState private var hovering = false

        private var height: CGFloat {
            switch controlSize {
            case .mini, .small: 22
            case .large, .extraLarge: 34
            default: 28
            }
        }

        private var padding: CGFloat {
            switch controlSize {
            case .mini, .small: 9
            case .large, .extraLarge: 18
            default: 13
            }
        }

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: controlSize == .small ? Theme.Radius.small : Theme.Radius.control,
                                         style: .continuous)
            let active = hovering && isEnabled
            label
                .foregroundStyle(ink)
                .background { background(shape, active: active) }
                .overlay { shape.fill(pressTint).allowsHitTesting(false) }
                .contentShape([.interaction, .focusEffect], shape)
                .opacity(isEnabled ? 1 : 0.42)
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1)
                .animation(Theme.Motion.quick(reduceMotion), value: hovering)
                .animation(Theme.Motion.quick(reduceMotion), value: configuration.isPressed)
                .onHover { hovering = $0 }
        }

        @ViewBuilder private var label: some View {
            if kind == .icon {
                configuration.label.labelStyle(.iconOnly)
                    .font(.system(size: 13, weight: .medium))
                    .frame(width: max(height, Theme.Size.iconButton), height: max(height, Theme.Size.iconButton))
            } else {
                configuration.label
                    .font(controlSize == .small ? .canopyCallout.weight(.medium)
                          : kind == .primary ? .body.weight(.semibold) : .canopyBodyMedium)
                    .lineLimit(1)
                    .padding(.horizontal, kind == .quiet ? padding - 3 : padding)
                    .frame(minHeight: height)
            }
        }

        private var ink: Color {
            switch kind {
            case .primary: .canopyOnAccent
            case .secondary: .canopyText
            case .quiet, .icon: hovering && isEnabled ? .canopyText : .canopyTextSecondary
            case .danger, .stop: .canopyDanger
            }
        }

        private var pressTint: Color {
            guard configuration.isPressed else { return .clear }
            return kind == .primary || scheme == .light ? .black.opacity(0.10) : .white.opacity(0.08)
        }

        @ViewBuilder
        private func background(_ shape: RoundedRectangle, active: Bool) -> some View {
            switch kind {
            case .primary:
                // A soft top light, like the system's own default button.
                shape.fill(.canopyAccentFill)
                    .overlay {
                        shape.fill(LinearGradient(colors: [.white.opacity(active ? 0.16 : 0.09), .white.opacity(active ? 0.06 : 0)],
                                                  startPoint: .top, endPoint: .bottom))
                    }
                    .shadow(color: .black.opacity(scheme == .dark ? 0.3 : 0.16), radius: 1, y: 0.5)
            case .secondary, .danger:
                shape.fill(scheme == .dark ? .canopyHover : .canopySurface)
                    .overlay { if active { shape.fill(.canopyWell) } }
                    .overlay { shape.strokeBorder(.canopyBorder) }
                    .shadow(color: .black.opacity(scheme == .dark ? 0 : 0.07), radius: 1, y: 0.5)
            case .stop:
                shape.fill(.canopyDangerTint)
                    .overlay { if active { shape.fill(.canopyDangerTint) } }
                    .overlay { shape.strokeBorder(.canopyDanger.opacity(0.55)) }
            case .quiet, .icon:
                shape.fill(active ? .canopyHover : .clear)
            }
        }
    }
}

/// Always on screen while Pip is doing something. Never inside a menu.
struct StopButton: View {
    var title = "Stop"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label { Text(title) } icon: { Image(systemName: "stop.fill").font(.system(size: 10)) }
        }
        .buttonStyle(CanopyButtonStyle(kind: .stop))
        .help("Stop now. You can also press Escape twice.")
        .accessibilityHint("You can also press Escape twice.")
    }
}

/// A key drawn as a key. Show only shortcuts that really work on this Mac.
struct Keycap: View {
    let key: String
    init(_ key: String) { self.key = key }

    var body: some View {
        Text(key)
            .font(.canopyCaption)
            .foregroundStyle(.canopyTextSecondary)
            .padding(.horizontal, 5)
            .frame(minWidth: 18, minHeight: 18)
            .background(.canopyWell, in: .rect(cornerRadius: 5, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(.canopyBorder) }
            .accessibilityLabel(spoken)
    }

    private var spoken: String {
        let names: [Character: String] = ["⌘": "Command", "⌥": "Option", "⌃": "Control", "⇧": "Shift", "↩": "Return"]
        if key == "Esc" { return "Escape" }
        return key.map { names[$0] ?? String($0) }.joined(separator: " ")
    }
}
