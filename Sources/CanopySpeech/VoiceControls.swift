import AVFoundation
import Speech
import SwiftUI
import UniformTypeIdentifiers

enum VoiceLanguage: String, CaseIterable {
    case english = "en-IN", hindi = "hi-IN", usEnglish = "en-US"

    var name: String {
        switch self {
        case .english: "English (India)"
        case .usEnglish: "English (US)"
        case .hindi: "हिन्दी"
        }
    }

    var supported: Bool {
        SFSpeechRecognizer.supportedLocales().contains {
            $0.identifier.replacingOccurrences(of: "_", with: "-") == rawValue
        }
    }

    enum Backend { case apple, whisper, unavailable }

    func backend(appleListed: Bool, localReady: Bool, allowNetwork: Bool) -> Backend {
        if self == .hindi && localReady && !allowNetwork { return .whisper }
        if appleListed { return .apple }
        return localReady ? .whisper : .unavailable
    }

    var whisperCode: String { String(rawValue.prefix(2)) }
}

// Every callback is tied to one recording, including permission prompts and timeouts.
struct VoiceState {
    enum Phase: Equatable { case idle, authorizing, recording, transcribing }
    private(set) var phase: Phase = .idle
    private(set) var id: UUID?

    mutating func begin() -> UUID? {
        guard phase == .idle else { return nil }
        let token = UUID()
        id = token
        phase = .authorizing
        return token
    }

    mutating func advance(_ token: UUID) -> Bool {
        guard id == token else { return false }
        switch phase {
        case .authorizing: phase = .recording
        case .recording: phase = .transcribing
        default: return false
        }
        return true
    }

    mutating func cancel() {
        id = nil
        phase = .idle
    }

    mutating func finish(_ token: UUID, final: String) -> String? {
        guard id == token, phase == .transcribing else { return nil }
        cancel()
        let text = final.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

/// Reports what the existing recording flow is doing; no audio or transcript is exposed.
public enum VoiceControlActivity: Equatable, Sendable {
    case idle, preparing, listening, transcribing, readyForReview, blocked, cancelled

    init(phase: VoiceState.Phase, stopped: Self) {
        switch phase {
        case .idle: self = stopped
        case .authorizing: self = .preparing
        case .recording: self = .listening
        case .transcribing: self = .transcribing
        }
    }
}

@MainActor
private final class VoiceSession: ObservableObject {
    @Published var language = VoiceLanguage.english
    @Published var allowNetwork = false
    @Published var status = ""
    @Published var model = Bundle.main.url(forResource: "ggml-base", withExtension: "bin")
    @Published var choosingModel = false
    @Published private(set) var state = VoiceState()
    @Published private var stoppedActivity: VoiceControlActivity = .idle

    var activity: VoiceControlActivity {
        VoiceControlActivity(phase: state.phase, stopped: stoppedActivity)
    }
    private var recorder: AVAudioRecorder?
    private var directory: URL?
    private var recognition: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var worker: Process?
    private var timeout: Task<Void, Never>?
    private var deliver: (@MainActor (String) -> Void)?
    private var audio: URL? { directory?.appendingPathComponent("command.wav") }

    var whisper: URL? {
        if let bundled = Bundle.main.url(forAuxiliaryExecutable: "whisper-cli") { return bundled }
        return ["/opt/homebrew/bin/whisper-cli", "/usr/local/bin/whisper-cli"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
            .map { URL(fileURLWithPath: $0) }
    }

    var backend: VoiceLanguage.Backend {
        language.backend(appleListed: language.supported, localReady: whisper != nil && model != nil,
                         allowNetwork: allowNetwork)
    }

    func cancel(_ message: String = "", activity: VoiceControlActivity = .idle) {
        stoppedActivity = activity
        state.cancel()
        timeout?.cancel()
        recorder?.stop()
        recorder = nil
        recognition?.cancel()
        recognition = nil
        recognizer = nil
        if let worker, worker.isRunning { worker.terminate() }
        worker = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        deliver = nil
        status = message
    }

    private func fail(_ message: String) { cancel(message, activity: .blocked) }

    func start(_ deliver: @escaping @MainActor (String) -> Void) async {
        guard let token = state.begin() else { return }
        status = "Checking permissions…"
        self.deliver = deliver
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            return fail("Use the bundled Canopy app for voice commands.")
        }
        if backend == .apple {
            guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
                return fail("Missing speech usage description.")
            }
            let authorized = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { @Sendable result in
                    continuation.resume(returning: result == .authorized)
                }
            }
            guard state.id == token else { return }
            guard authorized else { return fail("Enable Speech Recognition in Privacy & Security.") }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.rawValue)),
                  recognizer.isAvailable else { return fail("Apple speech recognition is unavailable.") }
            guard recognizer.supportsOnDeviceRecognition || allowNetwork else {
                return fail("This language requires Apple online recognition or a local language pack.")
            }
            self.recognizer = recognizer
        } else if whisper == nil || model == nil {
            return fail("Install whisper-cli and select a multilingual model or type your command.")
        }

        let authorized = await AVCaptureDevice.requestAccess(for: .audio)
        guard state.id == token else { return }
        guard authorized else { return fail("Enable Microphone in Privacy & Security.") }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(token.uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            directory = dir
            let recorder = try AVAudioRecorder(url: dir.appendingPathComponent("command.wav"), settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
            ])
            self.recorder = recorder
            guard recorder.record(forDuration: 30), state.advance(token) else {
                return fail("Could not start the microphone.")
            }
            status = "Recording up to 30 seconds. Stop to review the transcript."
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                if self?.state.id == token { self?.stop() }
            }
        } catch { fail("Unable to record. Check the input device.") }
    }

    func stop() {
        guard let token = state.id, state.phase == .recording, state.advance(token) else { return }
        recorder?.stop()
        recorder = nil
        timeout?.cancel()
        status = "Transcribing…"
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            if self?.state.id == token { self?.fail("Speech recognition timed out.") }
        }
        guard let audio else { return fail("Recording unavailable.") }
        if let recognizer {
            let request = SFSpeechURLRecognitionRequest(url: audio)
            request.requiresOnDeviceRecognition = !allowNetwork
            request.shouldReportPartialResults = false
            request.taskHint = .confirmation
            recognition = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
                guard result?.isFinal == true || error != nil else { return }
                let text = error == nil ? result?.bestTranscription.formattedString : nil
                Task { @MainActor in self?.complete(token, text) }
            }
        } else if let whisper, let model, let directory {
            let process = Process()
            process.executableURL = whisper
            let output = directory.appendingPathComponent("transcript")
            process.arguments = ["-m", model.path, "-l", language.whisperCode, "-f", audio.path,
                                 "-otxt", "-of", output.path, "-nt", "-np"]
            if language == .hindi, let grammar = Bundle.main.url(forResource: "hindi", withExtension: "gbnf") {
                process.arguments = (process.arguments ?? []) + [
                    "--grammar", grammar.path, "--grammar-rule", "root",
                    "--prompt", "कैलकुलेटर, सफारी, क्रोम, गेम, पोस्टर, नोट्स, खोलो, बनाओ।"
                ]
            }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] process in
                let text = process.terminationStatus == 0
                    ? try? String(contentsOf: output.appendingPathExtension("txt"), encoding: .utf8) : nil
                Task { @MainActor in self?.complete(token, text) }
            }
            worker = process
            do { try process.run() } catch { fail("Could not launch whisper-cli.") }
        } else { fail("Local transcription is unavailable.") }
    }

    private func complete(_ token: UUID, _ text: String?) {
        guard state.id == token else { return }
        guard let text, let command = state.finish(token, final: text) else {
            return fail("No transcript available. Retry or type your command.")
        }
        let callback = deliver
        cancel("Check the suggested app and action before running. Edit any incorrect words.", activity: .readyForReview)
        callback?(command)
    }
}

public struct VoiceControls: View {
    @StateObject private var voice = VoiceSession()
    private let onCommand: @MainActor (String) -> Void

    private let onActivityChange: @MainActor (VoiceControlActivity) -> Void

    public init(onActivityChange: @escaping @MainActor (VoiceControlActivity) -> Void = { _ in },
                onCommand: @escaping @MainActor (String) -> Void) {
        self.onActivityChange = onActivityChange
        self.onCommand = onCommand
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Picker("Voice", selection: $voice.language) {
                    ForEach(VoiceLanguage.allCases, id: \.self) { Text($0.name).tag($0) }
                }.disabled(voice.state.phase != .idle)
                if voice.state.phase == .idle {
                    Button { Task { await voice.start(onCommand) } } label: {
                        Label("Record", systemImage: "mic")
                    }.disabled(voice.backend == .unavailable)
                } else {
                    if voice.state.phase == .recording { Button("Stop") { voice.stop() } }
                    Button("Cancel") { voice.cancel(activity: .cancelled) }
                }
            }
            if voice.language.supported {
                Toggle("Allow sending audio to Apple for transcription", isOn: $voice.allowNetwork)
                    .disabled(voice.state.phase != .idle)
            }
            if !voice.language.supported || (voice.language == .hindi && !voice.allowNetwork) {
                HStack {
                    Button("Choose model") { voice.choosingModel = true }.disabled(voice.state.phase != .idle)
                    Text(voice.whisper == nil ? "Install whisper-cli for local Whisper." :
                         voice.model.map { "Local Whisper · " + $0.lastPathComponent } ?? "Select a multilingual Whisper model.")
                        .lineLimit(2)
                }
            }
            if !voice.status.isEmpty { Text(voice.status).fixedSize(horizontal: false, vertical: true) }
        }
        .font(.caption)
        .fileImporter(isPresented: $voice.choosingModel, allowedContentTypes: [.data]) { result in
            if let url = try? result.get() { voice.model = url }
        }
        .onChange(of: voice.language) { _, _ in voice.cancel(); voice.allowNetwork = false }
        .onChange(of: voice.activity) { _, activity in onActivityChange(activity) }
        .onDisappear {
            voice.cancel()
            onActivityChange(.idle)
        }
    }
}
