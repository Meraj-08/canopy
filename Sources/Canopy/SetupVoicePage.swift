import AppKit
import CanopyBrainClient
import Speech
import SwiftUI

/// Voice preferences that already exist: typed input, an explicit microphone
/// opt-in, and the transcription route. Replies stay written. Nothing records,
/// speaks, downloads, or sends while this page is shown.
@MainActor
public struct SetupVoicePage: View {
    @ObservedObject public var model: FirstRunSetupModel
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
        VStack(alignment: .leading, spacing: 10) {
            Text("Start recording separately in the assistant. You can review the text before sending.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 0) {
                textOnlyRow
                divider
                microphoneRow
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 1))

            Text("You can type in English, Hindi or Hinglish. Speech recognition depends on the languages and tools available on this Mac.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            DisclosureGroup("Speech recognition preferences") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("These choices guide setup checks. They do not install tools or switch the assistant’s speech engine.")
                        .font(.callout).foregroundStyle(.secondary)
                    ForEach(RouteCatalog.options(for: .transcription)) { option in
                        divider
                        routeRow(option)
                    }
                }.padding(.top, 6)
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

    private func routeDescription(_ option: RoleRouteConfiguration) -> String {
        if option.providerSpec.isEmpty { return "Skip speech recognition checks." }
        if option.providerSpec == RouteCatalog.localWhisper().providerSpec {
            return whisperTool && whisperModel
                ? "Local tool and model files found. Recognition has not been tested."
                : "The local tool or model files are missing. No download will start."
        }
        return option.costBasis.summary
    }

    private var textOnlyRow: some View {
        let inUse = !model.inputPreferences.microphoneOptIn && model.inputPreferences.typedInputEnabled
        return HStack(spacing: 10) {
            Image(systemName: inUse ? "checkmark.circle.fill" : "keyboard")
                .foregroundStyle(inUse ? .green : .secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Text only")
                    .font(.body.weight(.semibold))
                Text("Type in English or Hindi. Replies stay on screen.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if inUse {
                statusTag("Selected", label: "Text only: selected")
            } else {
                Button("Use") {
                    SetupVoiceChoice.useTextOnly(model)
                }
                .accessibilityHint("Turns microphone input off and keeps typed commands. Does not record or send.")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var microphoneRow: some View {
        let optedIn = model.inputPreferences.microphoneOptIn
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
                    ? "System permission is allowed. Recording is a separate action."
                    : "System permission is not allowed. Typed input still works.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Toggle(isOn: Binding(get: {
                model.inputPreferences.microphoneOptIn
            }, set: { value in
                if value {
                    SetupVoiceChoice.optInToMicrophone(model)
                } else {
                    SetupVoiceChoice.useTextOnly(model)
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
        .padding(.vertical, 8)
    }

    private func routeRow(_ option: RoleRouteConfiguration) -> some View {
        let selected = model.roleRoutes[.transcription]?.providerSpec == option.providerSpec
        let name = option.providerSpec.isEmpty ? "None" : option.displayName
        return HStack(spacing: 10) {
            Image(systemName: selected ? "checkmark.circle.fill" : "waveform")
                .foregroundStyle(selected ? .green : .secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.body.weight(.semibold))
                Text(routeDescription(option))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if selected {
                statusTag("Selected", label: "\(name): selected")
            } else {
                Button("Select") {
                    model.selectRoute(option, for: .transcription)
                }
                .accessibilityHint("Returns to sharing for review. No recording or download starts.")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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
