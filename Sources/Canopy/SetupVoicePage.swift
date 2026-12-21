import AppKit
import CanopyBrainClient
import Speech
import SwiftUI

/// Voice selection is shared with Settings. No microphone permission is requested here.
@MainActor
public struct SetupVoicePage: View {
    @ObservedObject public var model: FirstRunSetupModel
    var choice: VoiceChoice?
    @SetupState private var choosingProvider = false

    var voiceInputEnabled: Bool {
        guard let choice else { return model.inputPreferences.microphoneOptIn }
        return choice.selection.provider != .typing || choosingProvider
    }

    private func useTextOnly() {
        choosingProvider = false
        SetupVoiceChoice.useTextOnly(model)
        if let choice { choice.choose(.typing, language: choice.selection.language) }
    }
    private let supportedLocalesOverride: [String]?
    private let whisperToolOverride: Bool?
    private let whisperModelOverride: Bool?

    public init(
        model: FirstRunSetupModel,
        supportedLocales: [String]? = nil,
        whisperTool: Bool? = nil,
        whisperModel: Bool? = nil
    ) {
        self.model = model
        self.supportedLocalesOverride = supportedLocales
        self.whisperToolOverride = whisperTool
        self.whisperModelOverride = whisperModel
    }

    init(model: FirstRunSetupModel, choice: VoiceChoice, supportedLocales: [String]?) {
        self.init(model: model, supportedLocales: supportedLocales)
        self.choice = choice
    }

    private var supportedLocales: [String] {
        supportedLocalesOverride ?? SFSpeechRecognizer.supportedLocales().map(\.identifier)
    }

    private var whisperTool: Bool {
        whisperToolOverride ?? SetupLocalSpeechFiles.whisperToolInstalled
    }

    private var whisperModel: Bool {
        whisperModelOverride ?? SetupLocalSpeechFiles.bundledWhisperModelPresent
    }

    public var body: some View {
        if let choice {
            SharedPage(choice: choice, page: self)
        } else {
            content
        }
    }

    // The standalone preview initializer has no shared voice controller.
    private struct SharedPage: View {
        @ObservedObject var choice: VoiceChoice
        let page: SetupVoicePage

        var body: some View {
            page.content
                .onChange(of: choice.selection.provider) { _, _ in page.choosingProvider = false }
        }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(spacing: 0) {
                textOnlyRow
                divider
                microphoneRow
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 1))

            Text("Start recording in the assistant and review the text before sending.")
                .font(.body).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let choice, voiceInputEnabled {
                VoiceOptions(choice: choice) {
                    choosingProvider = false
                    SetupVoiceChoice.useTextOnly(model)
                }
            }
            DisclosureGroup("Language support on this Mac") {
                languageList.padding(.top, 6)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshPermissions()
        }
    }

    private var textOnlyRow: some View {
        let inUse = !voiceInputEnabled && (choice != nil || model.inputPreferences.typedInputEnabled)
        return HStack(spacing: 10) {
            Image(systemName: inUse ? "checkmark.circle.fill" : "keyboard")
                .foregroundStyle(inUse ? .green : .secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Text only")
                    .font(.body.weight(.semibold))
                Text("Type in English, Hindi or Hinglish.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if inUse {
                statusTag("Selected", label: "Text only: selected")
            } else {
                Button("Use") {
                    useTextOnly()
                }
                .accessibilityHint("Turns microphone input off and keeps typed commands. Does not record or send.")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
    }

    private var microphoneRow: some View {
        let optedIn = voiceInputEnabled
        let granted = model.permissions.microphone
        return HStack(spacing: 10) {
            Image(systemName: "mic.fill")
                .foregroundStyle(.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Microphone input")
                    .font(.body.weight(.semibold))
                Text(granted
                    ? "Microphone permission granted."
                    : "Requires microphone permission.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(isOn: Binding(get: {
                voiceInputEnabled
            }, set: { value in
                if value {
                    choosingProvider = choice != nil
                    SetupVoiceChoice.optInToMicrophone(model)
                } else {
                    useTextOnly()
                }
            })) {
                Text(optedIn ? "On" : "Off")
            }
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel("Microphone input")
            .accessibilityValue(optedIn ? "On" : "Off")
            .accessibilityHint("Opts in to voice input. Does not start the microphone or request access by itself.")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
    }

    private var languageList: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Languages on this Mac")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ForEach(SetupVoiceLanguages.catalog, id: \.identifier) { language in
                let appleListed = SetupVoiceLanguages.listed(language.identifier, in: supportedLocales)
                HStack(spacing: 8) {
                    Text(language.name)
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Text(appleListed ? "Apple Speech lists it" : "Not listed")
                        .font(.callout)
                        .foregroundStyle(appleListed ? .green : .secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(language.name): \(appleListed ? "listed by Apple Speech" : "not listed by Apple Speech")")
            }
            Text(SetupVoiceChoice.hindiNote(appleListed: SetupVoiceLanguages.listed("hi-IN", in: supportedLocales), whisperTool: whisperTool, whisperModel: whisperModel))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func statusTag(_ text: String, label: String) -> some View {
        Text(text)
            .font(.callout.weight(.semibold))
            .foregroundStyle(Color.primary)
            .accessibilityLabel(label)
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.primary.opacity(0.12))
            .frame(height: 1)
            .padding(.leading, 12)
            .accessibilityHidden(true)
    }
}
