import CanopyBrainClient
import SwiftUI

/// A few choices side by side. The arrow keys move the choice when it has focus, and
/// VoiceOver sees an ordinary picker.
struct SegmentPicker<Value: Hashable>: View {
    struct Option {
        let value: Value
        let title: String
        let symbol: String?
        init(_ value: Value, _ title: String, symbol: String? = nil) {
            self.value = value
            self.title = title
            self.symbol = symbol
        }
    }

    private let name: String
    private let options: [Option]
    @Binding private var selection: Value
    @Namespace private var space
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.isEnabled) private var isEnabled

    init(_ name: String, selection: Binding<Value>, options: [Option]) {
        self.name = name
        self.options = options
        _selection = selection
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.value) { option in
                let isOn = option.value == selection
                HStack(spacing: 5) {
                    if let symbol = option.symbol {
                        Image(systemName: symbol).font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isOn ? .canopyAccentText : .canopyTextSecondary)
                    }
                    Text(option.title).font(.canopyCallout.weight(.medium))
                        .foregroundStyle(isOn ? .canopyText : .canopyTextSecondary)
                }
                .padding(.horizontal, 11)
                .frame(minHeight: 24)
                .background {
                    if isOn {
                        let fill: Color = scheme == .dark && contrast == .standard ? .canopyBorder : .canopySurface
                        Capsule(style: .circular).fill(fill)
                            .overlay {
                                Capsule(style: .circular)
                                    .strokeBorder(contrast == .increased ? .canopyControlBorder : .canopyHairline)
                            }
                            .compositingGroup()
                            .shadow(color: .black.opacity(scheme == .dark ? 0.25 : 0.10), radius: 1.5, y: 0.5)
                            .matchedGeometryEffect(id: "choice", in: space)
                    }
                }
                .contentShape(.capsule)
                .onTapGesture { choose(option.value) }
            }
        }
        .padding(2)
        .background(.canopyWell, in: .capsule)
        .fixedSize()
        .opacity(isEnabled ? 1 : 0.5)
        .contentShape(.focusEffect, .capsule)
        .focusable(isEnabled, interactions: .activate)
        .onMoveCommand { direction in
            switch direction {
            case .left: step(-1)
            case .right: step(1)
            default: break
            }
        }
        .accessibilityRepresentation {
            Picker(name, selection: $selection) {
                ForEach(options, id: \.value) { Text($0.title).tag($0.value) }
            }
            .pickerStyle(.segmented)
        }
    }

    private func choose(_ value: Value) {
        guard isEnabled else { return }
        withAnimation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.86)) { selection = value }
    }

    private func step(_ offset: Int) {
        guard let index = options.firstIndex(where: { $0.value == selection }),
              options.indices.contains(index + offset) else { return }
        choose(options[index + offset].value)
    }
}

extension PipMode {
    var title: String {
        switch self {
        case .act: "Act"
        case .guide: "Guide"
        case .watch: "Watch"
        }
    }
}

extension SegmentPicker where Value == PipMode {
    /// Act, Guide and Watch.
    static func modes(_ selection: Binding<PipMode>) -> Self {
        Self("Mode", selection: selection, options: [
            Option(.act, "Act", symbol: "bolt.fill"), Option(.guide, "Guide", symbol: "hand.point.up.left.fill"),
            Option(.watch, "Watch", symbol: "eye.fill")
        ])
    }
}

extension View {
    /// Puts a plain text field in Canopy's well, with the macOS focus colour.
    ///
    ///     TextField("Task", text: $text, prompt: Text("Type a task").foregroundStyle(.canopyTextTertiary))
    ///         .focused($focused)
    ///         .canopyField(isFocused: focused)
    func canopyField(isFocused: Bool) -> some View {
        modifier(FieldSurface(isFocused: isFocused))
    }
}

private struct FieldSurface: ViewModifier {
    let isFocused: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
        content
            .textFieldStyle(.plain)
            .font(.canopyBody)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(minHeight: 32)
            .background(scheme == .dark ? .canopyWell : .canopySurface, in: shape)
            .overlay { shape.strokeBorder(.canopyControlBorder.opacity(isFocused ? 0 : 1)) }
            .overlay {
                shape.inset(by: -1.5)
                    .stroke(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: isFocused ? 3 : 0)
            }
            .animation(Theme.Motion.quick(reduceMotion), value: isFocused)
    }
}

/// How far through onboarding the user is.
struct StepDots: View {
    /// Counts from 1.
    let current: Int
    let total: Int
    var title: String? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 6) {
            ForEach(1...max(total, 1), id: \.self) { step in
                Capsule()
                    .fill(step == current ? .canopyAccent : step < current ? .canopyAccent.opacity(0.5) : .canopyBorder)
                    .frame(width: step == current ? 22 : 7, height: 7)
            }
        }
        .animation(Theme.Motion.quick(reduceMotion), value: current)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current) of \(total)" + (title.map { ": \($0)" } ?? ""))
    }
}

/// The time left to answer. The caller owns the clock, so the bar and the
/// words can never disagree with the real deadline.
struct CountdownBar: View {
    let secondsLeft: Double
    let total: Double
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let share = total > 0 ? min(1, max(0, secondsLeft / total)) : 0
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Rectangle().fill(.canopyWell)
                Rectangle().fill(share < 0.25 ? .canopyDanger : .canopyCaution)
                    .frame(width: geometry.size.width * share)
                    .animation(reduceMotion ? nil : .linear(duration: 1), value: share)
            }
        }
        .frame(height: 3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Time left")
        .accessibilityValue("\(Int(max(0, secondsLeft).rounded(.up))) seconds")
        .accessibilityAddTraits(.updatesFrequently)
    }
}

/// A small spinner. Holds still as three quarters of a ring with Reduce Motion.
struct BusyRing: View {
    var size: CGFloat = 13
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { timeline in
            let turn = reduceMotion ? 0 : timeline.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 0.9) / 0.9
            ZStack {
                Circle().stroke(.canopyAccentTint, lineWidth: 2)
                Circle().trim(from: 0, to: reduceMotion ? 0.75 : 0.28)
                    .stroke(.canopyAccent, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                    .rotationEffect(.degrees(turn * 360 - 90))
            }
        }
        .padding(1)
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// A dot that breathes while Watch is looking. Solid with Reduce Motion.
struct LiveDot: View {
    var tone: Tone = .accent
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: reduceMotion)) { timeline in
            let phase = timeline.date.timeIntervalSinceReferenceDate / Theme.Motion.pulse * 2 * .pi
            Circle().fill(tone.ink).opacity(reduceMotion ? 1 : 0.7 + 0.3 * cos(phase))
        }
        .frame(width: 7, height: 7)
        .accessibilityHidden(true)
    }
}
