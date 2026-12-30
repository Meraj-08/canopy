import CanopyBrainClient
import CanopyCore
import SwiftUI

/// Step 4. The task itself runs in Canopy's panel. This page starts it and shows
/// the steps and the result that were really reported.
struct OnboardingTaskPage: View {
    let task: OnboardingTask
    @Binding var draft: OnboardingDraft
    let send: (OnboardingAction) -> Void
    @FocusState private var fieldFocused: Bool

    var body: some View {
        OnboardingPage(look: look, title: title, text: text) {
            if !task.hasAccessibility && !task.isRunning {
                MessageCard("Canopy needs Accessibility",
                            message: "Allow Canopy in System Settings, then return here and press Start. Your task won’t run automatically.",
                            tone: .caution)
            } else {
                switch task.phase {
                case .choosing: choices
                case .askingPointer:
                    MessageCard("Turn on pointer and keyboard for Act?",
                                message: "Saves this for future Act tasks until you turn it off in Settings > Advanced. "
                                    + "Canopy will switch apps, click and type, and still ask before sensitive steps. "
                                    + "Click or type in the app it’s using to take over. "
                                    + "Turning it on returns to Start without running your task yet. "
                                    + "Keep off remembers to leave it off in Act.",
                                symbol: "cursorarrow.motionlines") {
                        Button("Turn on for Act") { send(.allowPointer) }.buttonStyle(.canopyPrimary)
                        Button("Keep off") { send(.declinePointer) }.buttonStyle(.canopySecondary)
                    }
                case .needsPointer:
                    MessageCard("Pointer and keyboard are off",
                                message: "To run it, turn on “Let Canopy use my pointer and keyboard” in Settings > Advanced. Or choose another task.",
                                symbol: "cursorarrow.motionlines") {
                        Button("Open Settings") { send(.openSettings) }.buttonStyle(.canopyPrimary)
                        Button("Choose another task") { send(.tryAnotherTask) }.buttonStyle(.canopySecondary)
                    }
                case .inputMonitoring(let state): inputMonitoring(state)
                case .task(let view): steps(view)
                }
            }
        }
        .announces("\(title). \(text)")
    }

    // MARK: Choosing

    @ViewBuilder private var choices: some View {
        CardSection {
            example(.act, "Canopy does it for you, in a new document")
            // Without a model Canopy can only follow direct commands.
            if task.hasModel {
                RowDivider(inset: 42)
                example(.guide, "Canopy shows you where, and you click")
            }
        }
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack {
                Text("Your task").font(.canopyHeadline).foregroundStyle(.canopyText).accessibilityHidden(true)
                Spacer()
                if task.hasModel {
                    SegmentPicker("Mode", selection: $draft.mode, options: [
                        .init(.act, "Act", symbol: "bolt.fill"), .init(.guide, "Guide", symbol: "hand.point.up.left.fill")
                    ])
                }
            }
            .padding(.horizontal, 2)
            TextField("Your task", text: $draft.text, prompt: Text("Or type your own…"), axis: .vertical)
                .lineLimit(1...3)
                .focused($fieldFocused)
                .canopyField(isFocused: fieldFocused)
            if !task.hasModel {
                Button("Choose a model for more complex tasks") { send(.fixModel) }.buttonStyle(.canopySecondary)
                Text("Without a model, Canopy follows direct commands, like “open Safari”.")
                    .font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 2)
            }
        }
        .padding(.top, Theme.Space.xs)
    }

    private func example(_ request: OnboardingRequest, _ detail: String) -> some View {
        ChoiceRow(request.text, detail: detail, isSelected: draft.text == request.text && draft.mode == request.mode) {
            draft = OnboardingDraft(request)
        }
    }

    // MARK: Before the first Act task

    @ViewBuilder private func inputMonitoring(_ state: OnboardingPermission) -> some View {
        CardSection {
            OnboardingPermissionRow(permission: .inputMonitoring, state: state, why: "So Canopy notices when you take over",
                                    symbol: "keyboard", send: send)
        }
        if state == .needsReopen { OnboardingReopenCard(send: send) }
        OnboardingPermissionHelp(permission: .inputMonitoring, state: state, send: send)
    }

    // MARK: Running and ended

    @ViewBuilder private func steps(_ view: TaskView) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(view.request).font(.canopyHeadline).foregroundStyle(.canopyText)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(view.steps) { StepRow($0.text, mark: $0.mark) }
            if view.steps.isEmpty && task.isRunning {
                StepRow("Looking at \(view.app ?? "your apps")…", mark: .working)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Theme.Space.l)
        .canopyCard()
        if task.isRunning {
            Text("Press Esc twice to stop. Click the app to take over.")
                .font(.canopyCallout).foregroundStyle(.canopyTextSecondary)
                .padding(.horizontal, 2)
        }
    }

    // MARK: The heading says where things stand

    private var heading: (title: String, text: String, look: MascotExpression) {
        let start = (title: OnboardingStep.firstTask.title, text: "This runs on your Mac, in your own apps.")
        guard task.hasAccessibility || task.isRunning else { return (start.title, start.text, .blocked) }
        switch task.phase {
        case .choosing: return (start.title, start.text, .idle)
        case .askingPointer: return ("One question first", "Saved for future Act tasks. You can change this anytime in Settings > Advanced.", .waitingApproval)
        case .needsPointer: return ("This task needs your pointer and keyboard", "Canopy didn’t start it. Nothing was changed.", .blocked)
        case .inputMonitoring: return ("One more thing from macOS", "Canopy must notice your own mouse and keys, to stop when you take over.", .waitingApproval)
        case .task(let view):
            if view.blocker != nil { return ("Canopy couldn’t go on", "Canopy’s panel says why, and what to do next.", .blocked) }
            switch view.state {
            case .ended(let end):
                let result = OnboardingResult(view, end: end)
                return (result.title, result.text, result.look)
            case .asking: return ("Canopy has a question", "Answer it in the card on your screen.", .waitingApproval)
            case .idle, .looking, .working: return ("Canopy is on it", "Follow along in Canopy’s panel.", .working)
            }
        }
    }

    private var title: String { heading.title }
    private var text: String { heading.text }
    private var look: MascotExpression { heading.look }
}
