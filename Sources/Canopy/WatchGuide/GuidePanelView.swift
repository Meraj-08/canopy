import CanopyBrainClient
import CanopyCore
import SwiftUI

/// Renders every Guide state in SPEC 3.5 and the live-voice refusal in SPEC 3.9.
/// Guide shows no live voice button, never clicks, types, or opens anything, and
/// emits only read-only guidance and optional written-hint actions.
struct GuidePanelView: View {
    let state: GuideStepState
    var showPip: Bool = true
    let send: (GuideAction) -> Void

    var body: some View {
        VStack(spacing: 6) {
            if showPip {
                Pip(state.pipExpression, width: 58)
            }
            GuidePanelCard(state: state, send: send)
        }
    }
}

/// The Guide card without the floating Pip above it.
struct GuidePanelCard: View {
    let state: GuideStepState
    var previewOnly = false
    let send: (GuideAction) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            RowDivider(inset: 0)
            content
                .padding(Theme.Space.l)
            RowDivider(inset: 0)
            footer
        }
        .frame(width: Theme.Size.panelWidth)
        .canopyPanelSurface(shadow: true)
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: Theme.Space.s) {
            headerPill
            Text(state.appName)
                .font(.canopyCallout)
                .foregroundStyle(.canopyTextSecondary)
                .lineLimit(1)
            Spacer(minLength: Theme.Space.s)
            if let badge = stepCounterText {
                Text(badge)
                    .font(.canopyCaption)
                    .foregroundStyle(.canopyTextTertiary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    @ViewBuilder private var headerPill: some View {
        switch state.status {
        case .pointing, .waitingForUserConfirmation:
            Tag("Guide", tone: .accent, symbol: "hand.point.up.left.fill")
        case .controlNotVisible, .liveVoiceUnavailable:
            Tag("Guide", tone: .caution, symbol: "exclamationmark.triangle.fill")
        case .completed:
            Tag("Guide finished", tone: .success)
        case .stopped:
            Tag("Stopped", tone: .neutral, symbol: "stop.circle.fill")
        }
    }

    private var stepCounterText: String? {
        guard let stepNumber = state.stepNumber else { return nil }
        if let total = state.totalSteps, total >= stepNumber {
            return "Step \(stepNumber) of \(total)"
        }
        return "Step \(stepNumber)"
    }

    // MARK: - Content

    @ViewBuilder private var content: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            switch state.status {
            case .pointing:
                stepHeader
                if let window = state.windowTitle, !window.isEmpty {
                    Text("In \(window) · Pip shows where to click and never clicks or types.")
                        .font(.canopyCallout)
                        .foregroundStyle(.canopyTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Pip shows where to click and never clicks or types.")
                        .font(.canopyCallout)
                        .foregroundStyle(.canopyTextSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                hintSection

            case .waitingForUserConfirmation:
                stepHeader
                MessageCard(
                    "Tell me when you’ve done it.",
                    message: "Pip can’t tell automatically whether this step is done yet.",
                    tone: .accent,
                    symbol: "hand.point.up.left.fill"
                )
                hintSection

            case .controlNotVisible(let windowName):
                stepHeader
                MessageCard(
                    "I can’t see that button",
                    message: "Open \(windowName) and I’ll look again.",
                    tone: .caution
                )
                hintSection

            case .liveVoiceUnavailable:
                MessageCard(
                    "Live voice guiding isn’t available right now",
                    message: "Pip can still guide you in writing. You can also speak your request with voice typing.",
                    tone: .caution
                )

            case .completed(let summary):
                MessageCard(
                    "Guide finished",
                    message: summary ?? "You finished all steps in \(state.appName).",
                    tone: .success
                )

            case .stopped:
                MessageCard(
                    "Guide stopped",
                    message: "Pip did not click or type anything.",
                    tone: .neutral,
                    symbol: "stop.circle.fill"
                )
            }
        }
    }

    private var stepHeader: some View {
        Text(state.stepTitle)
            #if DEBUG
            .preference(key: RenderedPanelLines.self, value: [state.stepTitle])
            #endif
            .font(.canopyHeadline)
            .foregroundStyle(.canopyText)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder private var hintSection: some View {
        if let hint = state.writtenHint, hint.isAvailable {
            GuideWrittenHintView(state: hint, send: send)
        }
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: Theme.Space.s) {
            switch state.status {
            case .pointing, .waitingForUserConfirmation:
                Button("Done") { send(.done) }
                    .buttonStyle(.canopyQuiet)
                    .controlSize(.small)
                Spacer()
                if !previewOnly {
                    Button("Show again") { send(.showAgain) }
                        .buttonStyle(.canopySecondary)
                        .controlSize(.small)
                    Button("Next") { send(.nextStep) }
                        .buttonStyle(.canopyPrimary)
                        .controlSize(.small)
                }

            case .controlNotVisible:
                Button("Done") { send(.done) }
                    .buttonStyle(.canopyQuiet)
                    .controlSize(.small)
                Spacer()
                Button("Show again") { send(.showAgain) }
                    .buttonStyle(.canopyPrimary)
                    .controlSize(.small)

            case .liveVoiceUnavailable:
                Button("Done") { send(.done) }
                    .buttonStyle(.canopyQuiet)
                    .controlSize(.small)
                Spacer()
                Button("Guide me in writing") { send(.acknowledgeLiveVoiceUnavailable) }
                    .buttonStyle(.canopyPrimary)
                    .controlSize(.small)

            case .completed, .stopped:
                Spacer()
                Button("Done") { send(.done) }
                    .buttonStyle(.canopyPrimary)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.canopyWell)
    }
}

/// Optional online written hint inside Guide (SPEC 3.5).
/// Hidden when local-only mode is on or no key is connected.
struct GuideWrittenHintView: View {
    let state: GuideWrittenHintState
    let send: (GuideAction) -> Void
    @FocusState private var fieldFocused: Bool

    var body: some View {
        if state.isAvailable {
            switch state.phase {
            case .collapsed:
                Button {
                    send(.openHint)
                } label: {
                    Label("Ask \(state.company) for a hint", systemImage: "questionmark.circle")
                }
                .buttonStyle(.canopySecondary)
                .controlSize(.small)

            case .composing(let question, let secretBlocked):
                composingCard(question: question, secretBlocked: secretBlocked)

            case .sending(let question):
                sendingCard(question: question)

            case .answered(let question, let answer):
                answeredCard(question: question, answer: answer)

            case .unavailable(let message):
                MessageCard("Hint unavailable", message: message, tone: .caution) {
                    Button("Try again") { send(.openHint) }.buttonStyle(.canopySecondary).controlSize(.small)
                    Button("Close") { send(.closeHint) }.buttonStyle(.canopyQuiet).controlSize(.small)
                }
            }
        }
    }

    private func composingCard(question: String, secretBlocked: Bool) -> some View {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let allowedBySecrets = !secretBlocked && RequestGuard.allows(question)
        let valid = WrittenHint.validQuestion(question)
        let canSend = valid && allowedBySecrets

        return VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.s) {
                Text("Ask \(state.company) for a hint")
                    .font(.canopyBodyMedium)
                    .foregroundStyle(.canopyText)
                Spacer(minLength: 0)
                Tag(state.modelName, tone: .accent, symbol: "cloud.fill")
            }

            Text(state.disclosureText)
                .font(.canopyCallout)
                .foregroundStyle(.canopyTextSecondary)
                .fixedSize(horizontal: false, vertical: true)

            TextField(
                "Your question",
                text: Binding(
                    get: { question },
                    set: { send(.updateHintQuestion($0)) }
                ),
                prompt: Text("Ask a question about this step").foregroundStyle(.canopyTextTertiary),
                axis: .vertical
            )
            .lineLimit(2...4)
            .focused($fieldFocused)
            .canopyField(isFocused: fieldFocused)

            if !allowedBySecrets {
                MessageCard(message: RequestGuard.refusal, tone: .danger)
            } else if question.utf8.count > 512 {
                Text("Your question is too long. Shorten it to send.")
                    .font(.canopyCaption)
                    .foregroundStyle(.canopyCaution)
            } else if !trimmed.isEmpty && !valid {
                Text("Keep your question on one line.")
                    .font(.canopyCaption)
                    .foregroundStyle(.canopyCaution)
            }

            HStack(spacing: Theme.Space.s) {
                Spacer()
                Button("Cancel") { send(.cancelHint) }
                    .buttonStyle(.canopyQuiet)
                    .controlSize(.small)
                Button("Ask \(state.company)") {
                    if canSend { send(.sendHint(trimmed)) }
                }
                .buttonStyle(.canopyPrimary)
                .controlSize(.small)
                .disabled(!canSend)
            }
        }
        .padding(12)
        .canopyCard()
    }

    private func sendingCard(question: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack(spacing: Theme.Space.s) {
                BusyRing(size: 13)
                Text("Asking \(state.company)…")
                    .font(.canopyBodyMedium)
                    .foregroundStyle(.canopyText)
                Spacer()
                Button("Cancel") { send(.cancelHint) }
                    .buttonStyle(.canopyQuiet)
                    .controlSize(.small)
            }
            Text(question)
                .font(.canopyCallout)
                .foregroundStyle(.canopyTextSecondary)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .canopyWell()
        }
        .padding(12)
        .canopyCard()
    }

    private func answeredCard(question: String, answer: String) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s) {
            HStack {
                Text("Hint from \(state.company)")
                    .font(.canopyBodyMedium)
                    .foregroundStyle(.canopyText)
                Spacer()
                Tag(state.modelName, tone: .accent, symbol: "cloud.fill")
            }
            Text(question)
                .font(.canopyCallout)
                .foregroundStyle(.canopyTextSecondary)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .canopyWell()
            Text(answer)
                .font(.canopyBody)
                .foregroundStyle(.canopyText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: Theme.Space.s) {
                Spacer()
                Button("Ask another") { send(.openHint) }
                    .buttonStyle(.canopySecondary)
                    .controlSize(.small)
                Button("Close") { send(.closeHint) }
                    .buttonStyle(.canopyQuiet)
                    .controlSize(.small)
            }
        }
        .padding(12)
        .canopyCard()
    }
}
