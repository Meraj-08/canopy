import CanopyBrainClient
import SwiftUI

/// The one field for a request, a correction and an answer. It never clears
/// itself: the owner clears the text after the request was accepted, so an
/// error cannot lose what the user typed.
struct PanelComposer: View {
    let presentation: PanelPresentation
    @Binding var text: String
    /// Incrementing this moves keyboard focus into the field (for example, Edit request).
    var focusRequest = 0
    let perform: (PanelAction) -> Void
    @FocusState private var focused: Bool

    private var state: PanelState { presentation.state }
    private var mode: PipMode { presentation.mode }
    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let fieldLabel = presentation.composerFieldLabel
        let sendLabel = presentation.composerSendLabel
        let allowsDefault = presentation.composerAllowsDefaultAction

        HStack(alignment: .bottom, spacing: 6) {
            // Wraps, so a long request stays readable. Return starts it unless a chooser holds the panel.
            TextField(fieldLabel, text: $text, prompt: Text(PanelCopy.placeholder(state, mode: mode)), axis: .vertical)
                .lineLimit(1...5)
                .labelsHidden()
                .focused($focused)
                .frame(minHeight: 28)
                .accessibilityLabel(fieldLabel)
            if let speakLabel = presentation.composerSpeakLabel {
                let recording = state.dictation == .listening
                let symbol = recording ? "mic.fill" : (presentation.composerStopsDictation ? "xmark.circle" : "mic")
                Button { perform(presentation.composerStopsDictation ? .stopSpeaking : .speak) } label: {
                    Label(speakLabel, systemImage: symbol)
                        .foregroundStyle(recording ? .canopyAccentText : .canopyTextSecondary)
                }
                .buttonStyle(.canopyIcon)
                .accessibilityLabel(speakLabel)
                .help(speakLabel)
            }
            Button(action: submit) {
                Image(systemName: "arrow.up").font(.system(size: 12, weight: .bold))
            }
            .buttonStyle(!presentation.hasMainButton ? .canopyPrimary : .canopySecondary)
            .defaultSubmitShortcut(allowsDefault)
            .accessibilityLabel(sendLabel)
            .help(allowsDefault ? "\(sendLabel) (Return)" : sendLabel)
            .disabled(isEmpty || !presentation.composerCanSend)
        }
        .canopyField(isFocused: focused)
        .onAppear { focused = presentation.composerTakesFocus }
        .onChange(of: focusRequest) { _, _ in focused = presentation.composerTakesFocus }
        .onChange(of: presentation.composerTakesFocus) { _, takes in focused = takes }
    }

    private func submit() {
        guard !isEmpty, presentation.composerCanSend else { return }
        perform(presentation.composerCorrects ? .correct(text) : .submit(text))
    }
}

private extension View {
    @ViewBuilder func defaultSubmitShortcut(_ enabled: Bool) -> some View {
        if enabled {
            keyboardShortcut(.defaultAction)
        } else {
            self
        }
    }
}
