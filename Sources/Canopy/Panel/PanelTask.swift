import CanopyBrainClient
import SwiftUI

/// What was asked, where, and for how long. Stop is always here while Pip works.
struct TaskHeader: View {
    @Environment(\.pipTextZoom) private var zoom
    let task: TaskView
    /// True after Stop is pressed and before the session confirms it.
    var stopPending = false
    let perform: (PanelAction) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: Theme.Space.m) {
            VStack(alignment: .leading, spacing: 3) {
                Text(task.request).font(zoom.font(.canopyHeadline, size: 14, weight: .semibold)).foregroundStyle(.canopyText)
                    .lineLimit(3)
                    .help(task.request)
                    .accessibilityAddTraits(.isHeader)
                TaskPlace(task: task)
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if task.isRunning {
                StopButton { perform(.stop) }
                    .keyboardShortcut(".", modifiers: .command)
                    .accessibilityValue(stopPending ? "Not stopped yet" : "Running")
            }
        }
    }
}

/// "In Finder · 0:12". The time runs only while the task does.
private struct TaskPlace: View {
    let task: TaskView

    var body: some View {
        if task.isRunning, let started = task.started {
            TimelineView(.periodic(from: started, by: 1)) { timeline in
                words(max(0, timeline.date.timeIntervalSince(started)))
            }
        } else if task.app != nil {
            words(nil)
        }
    }

    private func words(_ seconds: TimeInterval?) -> some View {
        let clock = seconds.map { value in
            let time = Duration.seconds(value.rounded(.down))
            return value < 3600 ? time.formatted(.time(pattern: .minuteSecond)) : time.formatted(.time(pattern: .hourMinuteSecond))
        }
        return Text([task.app.map { "In \($0)" }, clock].compactMap { $0 }.joined(separator: " · "))
            .font(.canopyCallout).monospacedDigit().foregroundStyle(.canopyTextSecondary)
            .accessibilityAddTraits(seconds == nil ? [] : .updatesFrequently)
    }
}

/// The steps that really happened, in order. After a task that stopped partway
/// they are grouped by what is certain.
struct TaskSteps: View {
    let task: TaskView
    var lastOnly = false

    private static let groups: [(title: String, marks: [StepMark])] = [
        ("Done", [.checked]), ("Sent, not checked", [.sent]), ("May have happened", [.unsure]),
        ("Not done", [.skipped, .failed])
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if task.end == .partly {
                ForEach(Self.groups, id: \.title) { group in
                    let steps = task.shownSteps.filter { group.marks.contains($0.mark) }
                    if !steps.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            Text(group.title).font(.canopyCaption).foregroundStyle(.canopyTextSecondary)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(steps) { MarkedStep(step: $0, saysMark: false) }
                        }
                    }
                }
            } else {
                ForEach(lastOnly ? task.shownSteps.suffix(1) : task.shownSteps[...]) { MarkedStep(step: $0, saysMark: true) }
            }
            if task.state == .looking {
                StepRow(PanelCopy.looking(at: task.app), mark: .working)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A step, with words beside every mark except checked. A step that was only
/// sent can then never be taken for a checked one.
private struct MarkedStep: View {
    @Environment(\.pipTextZoom) private var zoom
    let step: TaskStepItem
    let saysMark: Bool

    private var words: String? {
        switch step.mark {
        case .working, .checked: nil
        case .sent: "Not checked"
        case .unsure: "May have happened"
        case .skipped: "Skipped"
        case .failed: "Did not work"
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            StepRow(step.text, mark: step.mark)
            if saysMark, let words {
                Text(words).font(zoom.font(.canopyCaption, size: 11, weight: .medium))
                    .foregroundStyle(step.mark == .sent || step.mark == .skipped ? .canopyTextSecondary : step.mark.ink)
                    .fixedSize()
                    .accessibilityHidden(true)
            }
        }
    }
}

#if DEBUG
/// Hidden hosts have no AX children. Expose the actual rows for offline rendering tests.
struct RenderedPanelLines: PreferenceKey {
    static let defaultValue: [String] = []
    static func reduce(value: inout [String], nextValue: () -> [String]) { value += nextValue() }
}
#endif

/// How the task ended.
struct TaskOutcome: View {
    @Environment(\.pipTextZoom) private var zoom
    let message: PanelMessage

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: message.symbol).font(.system(size: 16, weight: .medium)).foregroundStyle(message.tone.ink)
                .frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(message.title).font(zoom.font(.canopyTitle, size: 17, weight: .semibold)).foregroundStyle(.canopyText).accessibilityAddTraits(.isHeader)
                if let line = message.line {
                    Text(verbatim: line).font(zoom.font(.canopyBody, size: 13)).foregroundStyle(.canopyTextSecondary).textSelection(.enabled)
                        #if DEBUG
                        .preference(key: RenderedPanelLines.self, value: [line])
                        #endif
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .contain)
    }
}

/// Buttons side by side, or one below the other when the words are too long.
struct ChoiceButtons: View {
    let choices: [PanelMessage.Choice]
    /// False when another card holds the screen's one primary action.
    var allowsPrimary = true
    var offersDirectCommands = false
    var showDirectCommands: () -> Void = {}
    let perform: (PanelAction) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.s) { buttons }
            VStack(alignment: .leading, spacing: Theme.Space.s) { buttons }
        }
    }

    @ViewBuilder private var buttons: some View {
        ForEach(Array(choices.enumerated()), id: \.offset) { index, choice in
            if choice.action == .stop {
                StopButton(title: choice.title) { perform(.stop) }
            } else {
                let isPrimary = allowsPrimary && index == 0 && choice.action != .endTask
                Button(choice.title) { perform(choice.action) }
                    .buttonStyle(isPrimary ? .canopyPrimary : .canopySecondary)
            }
        }
        if offersDirectCommands {
            Button("What works without one", action: showDirectCommands).buttonStyle(.canopySecondary)
        }
    }
}

/// Asks which installed app the user meant. Local only, never persisted, never
/// launches by default: the user picks one explicitly (by id + zero-based index)
/// once the original task ends, or cancels.
struct AmbiguousAppChooser: View {
    let choice: PanelAppChoice
    let isChoosingEnabled: Bool
    let choose: (UUID, Int) -> Void
    let dismiss: (UUID) -> Void
    @FocusState private var focused: AmbiguousAppFocus?

    private var subtitle: String {
        let base = "More than one app matches \u{201C}\(choice.requested)\u{201D}. Nothing was opened."
        return isChoosingEnabled ? base : "\(base) Wait for the current task to finish, or cancel."
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "questionmark.app.fill")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Tone.accent.ink)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text("Which one do you mean?")
                        .font(.canopyHeadline)
                        .foregroundStyle(.canopyText)
                        .accessibilityAddTraits(.isHeader)
                    Text(subtitle)
                        .font(.canopyCallout)
                        .foregroundStyle(.canopyTextSecondary)
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }

            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(choice.options.enumerated()), id: \.element.index) { position, option in
                    let choiceID = choice.id
                    let candidateIndex = option.index
                    Button { choose(choiceID, candidateIndex) } label: {
                        HStack(spacing: Theme.Space.s) {
                            Image(systemName: "macwindow")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.canopyTextSecondary)
                                .accessibilityHidden(true)
                            Text(option.name)
                                .font(.canopyBodyMedium)
                                .foregroundStyle(.canopyText)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.canopySecondary)
                    .disabled(!isChoosingEnabled)
                    .focused($focused, equals: .candidate(position))
                    .accessibilityLabel(option.name)
                    .accessibilityHint(isChoosingEnabled ? "Sends a new request to open \(option.name)"
                                       : "Wait for the current task to finish")
                }
            }
            .padding(.top, 2)

            HStack(spacing: Theme.Space.s) {
                let choiceID = choice.id
                Button("Cancel") { dismiss(choiceID) }
                    .buttonStyle(.canopySecondary)
                    .keyboardShortcut(.cancelAction)
                    .focused($focused, equals: .cancel)
                    .accessibilityHint("Closes these choices without opening an app")
                Spacer(minLength: 0)
                Text("On this Mac only")
                    .font(.canopyCaption)
                    .foregroundStyle(.canopyTextTertiary)
            }
            .padding(.top, 2)
        }
        .padding(14)
        .background { shape.fill(.canopySurface).overlay { shape.fill(Tone.accent.tint) } }
        .overlay { shape.strokeBorder(Tone.accent.ink.opacity(0.28)) }
        .onMoveCommand { direction in
            focused = AmbiguousAppFocus.move(from: focused, direction: direction,
                                             candidateCount: choice.options.count,
                                             canChoose: isChoosingEnabled)
        }
        .onExitCommand { dismiss(choice.id) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Which one do you mean?")
    }
}

/// The commands Pip follows without a model. A click fills the field and runs nothing.
struct DirectCommandList: View {
    let fill: (String) -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("What works without a model").font(.canopyHeadline).foregroundStyle(.canopyText)
                        .accessibilityAddTraits(.isHeader)
                    Text("These run on this Mac and send nothing. Click one to put it in the field.")
                        .font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Button(action: close) { Label("Close list", systemImage: "xmark") }.buttonStyle(.canopyIcon)
                    .accessibilityLabel("Close list")
            }
            VStack(alignment: .leading, spacing: Theme.Space.s) {
                ForEach(PanelCopy.directCommands, id: \.name) { group in
                    HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
                        Text(group.name).font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                            .frame(width: 108, alignment: .leading)
                        FlowRow(spacing: 6) {
                            ForEach(group.examples, id: \.self) { example in
                                Button(example) { fill(example) }.buttonStyle(.canopySecondary).controlSize(.small)
                                    .accessibilityHint("Puts this in the field")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
        }
    }
}

/// Lays views out like words, on as many lines as they need.
struct FlowRow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let arranged = arrange(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: proposal.width ?? arranged.size.width, height: arranged.size.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, origin) in zip(subviews, arrange(subviews, width: bounds.width).origins) {
            view.place(at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y), proposal: .unspecified)
        }
    }

    private func arrange(_ subviews: Subviews, width: CGFloat) -> (origins: [CGPoint], size: CGSize) {
        var origins: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width + 0.5 { x = 0; y += line + spacing; line = 0 }
            origins.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            line = max(line, size.height)
            widest = max(widest, x - spacing)
        }
        return (origins, CGSize(width: widest, height: y + line))
    }
}

/// As tall as its content, up to a limit. Put a scroll view inside.
struct AtMost: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let size = subviews.first?.sizeThatFits(.init(width: proposal.width, height: nil)) ?? .zero
        return CGSize(width: proposal.width ?? size.width, height: min(size.height, height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: .init(bounds.size))
    }
}
