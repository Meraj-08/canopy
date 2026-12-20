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
            Text("Answers are written on screen. The microphone stays off until you opt in.")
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

            Text("Speech to text")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            VStack(spacing: 0) {
                let options = RouteCatalog.options(for: .transcription)
                ForEach(Array(options.enumerated()), id: \.element.providerSpec) { index, option in
                    if index > 0 { divider }
                    routeRow(option)
                }
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.04)))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.primary.opacity(0.12), lineWidth: 1))

            Text(routeNote)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            languageList

            Text("Hinglish is not a separate Apple Speech locale. You can type it. This page does not speak replies.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshPermissions()
        }
    }

    private var routeNote: String {
        if !model.inputPreferences.microphoneOptIn {
            return "Text only is in use. A speech route stays idle until you opt in. Nothing is downloaded or sent from this page."
        }
        let reason = model.roleRoutes[.transcription]?.readiness.reason ?? "No transcription route is selected."
        return "Microphone input is opted in. \(reason) Audio is not captured on this page."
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
                statusTag("In use", label: "Text only: in use")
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
                    ? "System permission is allowed. Canopy still waits for this opt-in."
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
        let qualified = selected && model.roleRoutes[.transcription]?.readiness.status == .qualifiedForThisTask
        let inUse = selected && model.inputPreferences.microphoneOptIn && qualified
        return HStack(spacing: 10) {
            Image(systemName: inUse ? "checkmark.circle.fill" : "waveform")
                .foregroundStyle(inUse ? .green : .secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(option.displayName)
                    .font(.body.weight(.semibold))
                Text(selected
                    ? (model.roleRoutes[.transcription]?.readiness.reason ?? option.readiness.reason)
                    : option.costBasis.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if inUse {
                statusTag("In use", label: "\(option.displayName): in use")
            } else if selected {
                statusTag("Selected", label: "\(option.displayName): selected")
            } else {
                Button("Use") {
                    model.selectRoute(option, for: .transcription)
                }
                .accessibilityHint("Selects this transcription route. Does not opt in the microphone, download a model, or send audio.")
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
            .foregroundStyle(.green)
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
