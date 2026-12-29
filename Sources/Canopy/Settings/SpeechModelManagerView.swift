import AVFoundation
import Combine
import CanopySpeech
import SwiftUI

struct SpeechModelManagerView: View {
    @ObservedObject var choice: VoiceChoice
    @KitState private var requested: WhisperModel?
    var importBase: (() -> Void)? = nil
    @KitState private var query = ""
    @KitState private var removing: WhisperModel?

    static func matches(_ query: String, model: WhisperModel?) -> Bool {
        let description = model.map { "\($0.title) multilingual English Hindi हिन्दी Hinglish auto en-IN en-US hi-IN" }
            ?? "macOS Apple Speech on-device English Hindi हिन्दी en-IN en-US hi-IN"
        return query.split(whereSeparator: \.isWhitespace).allSatisfy {
            description.localizedCaseInsensitiveContains(String($0))
        }
    }

    var body: some View {
        CardSection("Speech models", footer: "Whisper supports English and Hindi. Hinglish uses automatic detection and may miss language changes. Downloads come from Hugging Face.") {
            TextField("Search by model or language", text: $query)
            if Self.matches(query, model: nil) {
                let available = choice.selection.language.onDevice && choice.permitted(.apple)
                SettingRow("macOS · On-device", detail: available ? "Drafts only · Switching turns off live voice" : "Drafts only · Unavailable for this language or launch configuration") {
                    if available && choice.selection.provider == .apple {
                        Text("Selected")
                    } else {
                        Button("Switch") { choice.choose(.apple, language: choice.selection.language) }
                            .disabled(!available || choice.busy)
                    }
                }
            }
            let results = WhisperModel.allCases.filter { Self.matches(query, model: $0) }
            if results.isEmpty && !Self.matches(query, model: nil) { Text("No matching speech models.") }
            ForEach(results) { model in
                RowDivider()
                modelRow(model)
            }
            if choice.helper == nil {
                Text("Whisper verification requires the bundled helper and test audio. You can still type.")
            }
            if choice.busy && choice.preparing != nil {
                SettingRow("Preparing speech model") {
                    ProgressView().controlSize(.small)
                    Button("Cancel") { choice.cancel() }
                }
            }
            if !choice.status.isEmpty { Text(choice.status) }
        }
        .task(id: choice.busy) { await choice.inspect() }
        .alert("Download \(requested?.title ?? "model")?", isPresented: Binding(
            get: { requested != nil }, set: { if !$0 { requested = nil } }
        ), presenting: requested) { model in
            Button("Download and use") { choice.prepare(model, download: true) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in Text("Allow this download from Hugging Face. Canopy switches only after verification and an offline test.") }
        .alert("Remove \(removing?.title ?? "model") from this Mac?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { model in
            Button("Remove", role: .destructive) { Task { await choice.remove(model) } }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func modelRow(_ model: WhisperModel) -> some View {
        let installed = choice.installed.contains(model)
        let active = choice.selection.model == model
        let verified = active && choice.liveRoute() != nil
        let size = ByteCountFormatter.string(fromByteCount: model.byteCount, countStyle: .file)
        let permitted = choice.helper != nil && choice.permitted(.whisper, model: model)
        return SettingRow(model.title, detail: size + " · Multilingual" + (verified ? " · Verified for live voice" : installed ? " · Installed" : "")) {
            if verified {
                Text("Selected")
            } else {
                if model == .base, !installed, let importBase {
                    Button("Import…", action: importBase).disabled(!permitted)
                }
                Button(installed ? "Verify and use" : "Download and use") {
                    if installed { choice.prepare(model, download: false) }
                    else { requested = model }
                }.disabled(!permitted)
                if installed && !active {
                    Button("Remove", role: .destructive) { removing = model }
                }
            }
        }.disabled(choice.busy)
    }
}

/// Keep the audio tap lifetime independent of the next SwiftUI render.
/// Reviewed dictation announces its changes before updating its private state.
@MainActor
final class MicrophoneTestLease {
    private var subscriptions = Set<AnyCancellable>()
    private var release: (() -> Void)?

    private let valid: () -> Bool

    static func available(live: Bool, reviewing: Bool, working: Bool, handoff: Bool, allowed: Bool) -> Bool {
        allowed && !live && !reviewing && !working && !handoff
    }

    init(live: Published<Bool>.Publisher, working: Published<Bool>.Publisher,
         reviewing: ObservableObjectPublisher, handoff: Published<Task<Void, Never>?>.Publisher,
         valid: @escaping () -> Bool, release: @escaping () -> Void) {
        self.valid = valid
        self.release = release
        handoff.sink { [weak self] task in
            if task != nil { self?.stop() }
        }.store(in: &subscriptions)
        live.merge(with: working).filter { $0 }.sink { [weak self] _ in
            self?.stop()
        }.store(in: &subscriptions)
        reviewing.sink { [weak self] _ in self?.stop() }.store(in: &subscriptions)
    }

    func observeConfiguration(of engine: AVAudioEngine) {
        NotificationCenter.default.publisher(for: .AVAudioEngineConfigurationChange, object: engine)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.stop() }
            .store(in: &subscriptions)
    }

    func check() -> Bool {
        guard release != nil, valid() else { stop(); return false }
        return true
    }

    func start(_ begin: () throws -> Void) throws -> Bool {
        guard check() else { return false }
        do { try begin() } catch { stop(); throw error }
        return check()
    }

    func stop() {
        let cleanup = release
        release = nil
        cleanup?()
    }
}

/// Measures peak amplitude only. No audio leaves the tap or reaches a recognizer.
struct MicrophoneTestView: View {
    @Environment(\.controlActiveState) private var windowState
    @ObservedObject private var session: LiveSessionController
    @ObservedObject private var reviewed: VoiceSession
    @ObservedObject private var choice: VoiceChoice
    @KitState private var lease: MicrophoneTestLease?

    private let allowed: Bool

    init(session: LiveSessionController, allowed: Bool) {
        self.allowed = allowed
        self.session = session
        reviewed = session.reviewedVoice
        choice = session.voiceChoice
    }

    private var available: Bool {
        MicrophoneTestLease.available(live: session.micEnabled, reviewing: reviewed.isActive, working: session.isRunning,
                                      handoff: session.voiceHandoff != nil, allowed: allowed)
    }

    @KitState private var running = false
    @KitState private var peak: Float = 0
    @KitState private var result = ""
    @KitState private var token = UUID()

    var body: some View {
        let detail = !allowed ? "Allow microphone access before testing."
            : available ? result : "Finish your task, live listening or dictation before testing."
        SettingRow("Input test", detail: running ? "Speak now · Stops after 4 seconds" : detail) {
            if running { ProgressView(value: min(1, peak * 5)).frame(width: 70) }
            Button(running ? "Stop" : "Test microphone") {
                if running { stop() } else if available {
                    peak = 0
                    result = ""
                    token = UUID()
                    running = true
                }
            }.disabled(!running && !available)
        }
        .task(id: token) { [token] in if running { await measure(token) } }
        .onChange(of: available) { if !available { stop() } }
        .onChange(of: choice.selectedMicrophoneUID) { stop() }
        .onChange(of: windowState) { if windowState == .inactive { stop() } }
        .onDisappear { stop() }
    }

    private func stop() {
        lease?.stop()
        lease = nil
        running = false
        token = UUID()
        result = ""
    }

    private func measure(_ id: UUID) async {
        defer { if token == id { running = false } }
        guard windowState != .inactive, available, running, id == token, !Task.isCancelled else { return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            result = "Allow microphone access before testing."
            return
        }
        let engine = AVAudioEngine()
        result = "Input unavailable. Check the selected microphone."
        let uid = choice.selectedMicrophoneUID
        let device: AudioDeviceID
        if let uid {
            guard let selected = VoiceInputDeviceMonitor.inputDevice(forUID: uid),
                  VoiceInputDeviceMonitor.bindInputDevice(selected, to: engine) else { return }
            device = selected
        } else {
            guard let current = VoiceInputDeviceMonitor.defaultInput() else { return }
            device = current
        }
        guard VoiceInputDeviceMonitor.boundInput(of: engine) == device else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { return }
        let tap: @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void = { buffer, _ in
            guard let samples = buffer.floatChannelData?[0] else { return }
            let value = Self.amplitude(UnsafeBufferPointer(start: samples, count: Int(buffer.frameLength)))
            Task { @MainActor in
                if token == id && running && lease?.check() == true { peak = max(peak, value) }
            }
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format, block: tap)
        let capture = MicrophoneTestLease(live: session.$micEnabled, working: session.$isRunning,
                                          reviewing: reviewed.objectWillChange, handoff: session.$voiceHandoff,
                                          valid: {
            guard available, running, token == id, !Task.isCancelled,
                  AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
                  choice.selectedMicrophoneUID == uid, VoiceInputDeviceMonitor.boundInput(of: engine) == device
            else { return false }
            if let uid { return VoiceInputDeviceMonitor.inputDevice(forUID: uid) == device }
            return VoiceInputDeviceMonitor.defaultInput() == device
        }) {
            engine.stop()
            input.removeTap(onBus: 0)
            if token == id { running = false }
        }
        capture.observeConfiguration(of: engine)
        lease = capture
        defer {
            capture.stop()
            if token == id { lease = nil }
        }
        guard available, running, !Task.isCancelled else { return }
        do {
            guard try capture.start({ try engine.start() }) else { return }
            try await Task.sleep(for: .seconds(4))
            if capture.check() { result = peak > 0.01 ? "Input detected." : "No clear input detected." }
        } catch {}
    }

    nonisolated static func amplitude(_ samples: UnsafeBufferPointer<Float>) -> Float {
        samples.reduce(0) { $1.isFinite ? max($0, abs($1)) : $0 }
    }
}
