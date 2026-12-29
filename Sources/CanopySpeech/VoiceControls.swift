import AVFoundation
import Accelerate
import CoreAudio
import os
import Speech
import SwiftUI


package enum VoiceLanguage: String, CaseIterable, Codable {
    case english = "en-IN", hindi = "hi-IN", hinglish = "auto", usEnglish = "en-US"

    package var name: String {
        switch self {
        case .english: "English (India)"
        case .usEnglish: "English (US)"
        case .hindi: "हिन्दी"
        case .hinglish: "Hinglish"
        }
    }

    package var onDevice: Bool {
        guard self != .hinglish, SFSpeechRecognizer.supportedLocales().contains(where: {
            $0.identifier.replacingOccurrences(of: "_", with: "-") == rawValue
        }), let recognizer = SFSpeechRecognizer(locale: Locale(identifier: rawValue)) else { return false }
        return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

    package var whisperCode: String { self == .hinglish ? rawValue : String(rawValue.prefix(2)) }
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

struct MicrophoneContinuity {
    let startedAt: TimeInterval
    private(set) var lastPosition: TimeInterval = 0

    mutating func isContinuous(recording: Bool, position: TimeInterval, now: TimeInterval) -> Bool {
        guard recording, position.isFinite, now.isFinite, now >= startedAt,
              position >= lastPosition, now - startedAt - position <= 0.35 else { return false }
        lastPosition = position
        return true
    }
}

/// The same scaled RMS thresholds as live input, with hysteresis around silence.
package enum VoiceMeter {
    package static func detectsSound(rms: Float, previouslyActive: Bool) -> Bool {
        rms.isFinite && rms * 3 >= (previouslyActive ? 0.05 : 0.10)
    }
}

private final class StreamingMicrophone: Sendable {
    private let meter = OSAllocatedUnfairLock(initialState: (elapsed: TimeInterval.zero, rms: Float.zero, origin: TimeInterval?.none))

    var origin: TimeInterval? { meter.withLock { $0.origin } }
    func invalidateOrigin() { meter.withLock { $0.origin = nil } }

    var elapsed: TimeInterval { meter.withLock { $0.elapsed } }
    func takeLevel() -> Float {
        meter.withLock {
            let level = $0.rms
            $0.rms = 0
            return level
        }
    }

    func tap(for request: SFSpeechAudioBufferRecognitionRequest) -> AVAudioNodeTapBlock {
        { [self] buffer, time in
            request.append(buffer)
            self.recordMetrics(buffer, time)
        }
    }

    func fileTap(converter: AVAudioConverter, outputFormat: AVAudioFormat, file: AVAudioFile) -> AVAudioNodeTapBlock {
        { [self] buffer, time in
            self.recordMetrics(buffer, time)
            let ratio = outputFormat.sampleRate / max(1, buffer.format.sampleRate)
            let frameCapacity = AVAudioFrameCount(max(1, Int((Double(buffer.frameLength) * ratio).rounded(.up)) + 16))
            guard let converted = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: frameCapacity) else {
                return self.invalidateOrigin()
            }
            var supplied = false
            var conversionError: NSError?
            let status = converter.convert(to: converted, error: &conversionError) { _, outStatus in
                if supplied {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                supplied = true
                outStatus.pointee = .haveData
                return buffer
            }
            guard status != .error, conversionError == nil, converted.frameLength > 0 else { return self.invalidateOrigin() }
            // Preserve the 30-second WAV cap even if the main actor is delayed.
            let remaining = AVAudioFramePosition(outputFormat.sampleRate * 30) - file.framePosition
            guard remaining > 0 else { return }
            converted.frameLength = min(converted.frameLength, AVAudioFrameCount(remaining))
            do { try file.write(from: converted) } catch { self.invalidateOrigin() }
        }
    }

    private func recordMetrics(_ buffer: AVAudioPCMBuffer, _ time: AVAudioTime) {
        let duration = Double(buffer.frameLength) / max(1, buffer.format.sampleRate)
        var rms: Float = 0
        if let data = buffer.floatChannelData, buffer.frameLength > 0 {
            vDSP_rmsqv(data[0], vDSP_Stride(buffer.stride), &rms, vDSP_Length(buffer.frameLength))
        }
        meter.withLock { [rms] in
            let host = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : nil
            let meterElapsed = $0.elapsed
            if meterElapsed == 0 {
                $0.origin = host
            } else if let origin = $0.origin, host.map({ abs($0 - origin - meterElapsed) > 0.03 }) ?? true {
                $0.origin = nil
            }
            $0.elapsed += duration
            $0.rms = max($0.rms, rms)
        }
    }
}

package enum SpokenInterrupt {
    private static let phrases: Set<String> = [
        "stop", "stop stop", "stop it", "stop that", "stop karo", "stop listening", "stop recording",
        "stop the task", "stop the current task",
        "cancel", "cancel it", "cancel that", "cancel recording", "cancel the task", "cancel the current task",
        "abort", "abort karo", "halt", "take over", "takeover", "i'll take over", "i will take over", "let me take over",
        "ruko", "ruko ruko", "roko", "roko roko", "ruk", "ruk ja", "ruk jaa", "ruk jao", "rok do",
        "rukiye", "rokiye", "band karo", "band kar do", "bandh karo", "bandh kar do", "cancel karo",
        "chhod do", "chhodo", "chhod", "bas kar", "bas karo", "mat kar", "mat karo",
        "sunna band karo", "sunna band kar do",
        "main sambhal lunga", "main sambhal lungi", "main sambhalta hoon", "main sambhalta hun", "main sambhalti hoon",
        "nahi ruko",
        "स्टॉप", "कैंसल", "कैंसल करो",
        "रोको", "रोको रोको", "रुको", "रुको रुको", "रुक जा", "रुक जाओ", "रोक दो", "रोक दीजिए", "रुकिए",
        "बंद करो", "बंद कर दो", "बन्द करो", "बन्द कर दो", "बंद कीजिए", "बन्द कीजिए", "रद्द करो", "रद करो",
        "छोड़ दो", "छोड़ो", "छोड़", "बस कर", "बस करो", "मत करो",
        "सुनना बंद करो", "सुनना बंद कर दो", "सुनना बन्द करो", "सुनना बन्द कर दो",
        "मैं संभाल लूँगा", "मैं संभाल लूंगा", "मैं संभाल लूँगी", "मैं संभालता हूँ", "मैं संभालता हूं", "मैं संभालती हूँ"
    ]

    private static let finalPhrases: Set<String> = [
        "stop voice capture", "i'll take it from here", "i will take it from here", "let me take it from here"
    ]

    package static func addressedText(_ transcript: String) -> String? {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = /^(?:(?:hey|ok|okay|हे|अरे)\s+)?(?:canopy|कैनोपी|कैनेपी)[,.:!?।\s]+/.ignoresCase()
        guard let match = text.firstMatch(of: prefix) else { return nil }
        let request = text[match.range.upperBound...]
        return request.isEmpty ? nil : String(request)
    }

    private static func matchesNormalized(_ candidate: String, isFinal: Bool) -> Bool {
        let phrase = candidate.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?:।"))
            .replacing(/^(?:please|कृपया|no|nahi|nahin|नहीं)[ ,]+/, with: "")
            .replacing(/[ ,]+(?:now|please|अभी|abhi)$/, with: "")
        return phrases.contains(phrase) || (isFinal && finalPhrases.contains(phrase))
    }

    private static func isExplicitCommandSuffix(_ tail: String) -> Bool {
        let cleaned = tail.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?:।"))
        guard !cleaned.isEmpty else { return false }
        let target: String?
        if let m = cleaned.wholeMatch(of: /^(?:open|launch|start)\s+([A-Za-z0-9.\-\p{Devanagari}]+(?:\s+[A-Za-z0-9.\-\p{Devanagari}]+)?)$/) {
            target = String(m.1)
        } else if let m = cleaned.wholeMatch(of: /^([A-Za-z0-9.\-\p{Devanagari}]+(?:\s+[A-Za-z0-9.\-\p{Devanagari}]+)?)\s+(?:kholo|khol do|chalu karo|खोलो)$/) {
            target = String(m.1)
        } else {
            return false
        }
        guard let target else { return false }
        let blocked: Set<String> = ["and", "or", "then", "is", "are", "was", "were", "the", "aur", "phir", "ya", "और", "या", "फिर"]
        return target.split(whereSeparator: \.isWhitespace).allSatisfy { !blocked.contains($0.lowercased()) }
    }

    package static func matches(_ transcript: String, isFinal: Bool = true) -> Bool {
        let addressed = addressedText(transcript)
        let command = addressed ?? transcript
        let words = command.lowercased().replacingOccurrences(of: "’", with: "'")
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if matchesNormalized(words, isFinal: isFinal) { return true }
        if addressed != nil, let comma = words.firstIndex(of: ",") {
            let head = String(words[..<comma])
            let tail = String(words[words.index(after: comma)...])
            if isExplicitCommandSuffix(tail) {
                return matchesNormalized(head, isFinal: isFinal)
            }
        }
        return false
    }
}

enum ReviewedTranscript: Equatable {
    case stop, empty, needsWake, draft(String)

    static func interpret(_ transcript: String, requiresWake: Bool) -> Self {
        let text = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if SpokenInterrupt.matches(text) { return .stop }
        guard !text.isEmpty else { return .empty }
        if requiresWake {
            guard let addressed = SpokenInterrupt.addressedText(text) else { return .needsWake }
            return .draft(addressed)
        }
        return .draft(text)
    }
}

/// Pure helpers for incremental Whisper CLI preview updates.
/// Shared invariants with Python's `stabilize_partial_text` and windowed `VoiceInput`:
/// - monotonic preview updates that suppress shorter-window truncation flicker,
/// - real corrections (including Hindi/Hinglish revisions) are still emitted,
/// - Unicode NFC and Devanagari combining marks are preserved,
/// - partial WAV snapshots patch RIFF/data chunk sizes so whisper-cli can read an in-progress recording.
package enum WhisperPartialPreview {
    package static let minWindowBytes = 12_800   // 400 ms at 16 kHz mono PCM16
    package static let stepWindowBytes = 19_200  // 600 ms at 16 kHz mono PCM16
    package static let maxSnapshotBytes = 16_000 * 2 * 30 + 4_096

    package static func normalize(_ raw: String) -> String? {
        guard !raw.contains("\u{FFFD}") else { return nil }
        let nfc = raw.precomposedStringWithCanonicalMapping
        let collapsed = nfc.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !collapsed.isEmpty else { return nil }
        guard collapsed.unicodeScalars.allSatisfy({ $0.value >= 32 && $0.value != 127 }) else {
            return nil
        }
        return collapsed
    }

    package static func stabilize(previous: String, candidate: String) -> String? {
        let prev = normalize(previous)
        guard let next = normalize(candidate) else { return prev }
        guard let prev else { return next }
        if next == prev || next.hasPrefix(prev) { return next }
        if prev.hasPrefix(next) { return prev }
        return next
    }

    package static func shouldRunWindow(
        byteCount: Int,
        lastByteCount: Int,
        minBytes: Int = minWindowBytes,
        stepBytes: Int = stepWindowBytes
    ) -> Bool {
        guard byteCount >= minBytes else { return false }
        return byteCount - lastByteCount >= stepBytes
    }

    package static func runArguments(
        modelPath: String,
        languageCode: String,
        audioPath: String,
        outputPrefix: String
    ) -> [String] {
        ["-m", modelPath, "-l", languageCode, "-f", audioPath, "-otxt", "-of", outputPrefix, "-oj", "-np"]
    }

    /// Copies an in-progress 16 kHz PCM16 WAV file and patches RIFF/data sizes so whisper-cli can read it.
    /// Returns the PCM byte count on success, or nil if the header is incomplete or non-WAV.
    package static func snapshotWav(from source: URL, to destination: URL) -> Int? {
        guard let data = try? Data(contentsOf: source, options: .mappedIfSafe),
              data.count >= 44,
              data.count <= maxSnapshotBytes,
              data.prefix(4) == Data("RIFF".utf8),
              data.subdata(in: 8..<12) == Data("WAVE".utf8)
        else { return nil }

        var patched = data
        var offset = 12
        var dataOffset: Int?
        while offset + 8 <= patched.count {
            let chunkID = patched.subdata(in: offset..<(offset + 4))
            if chunkID == Data("data".utf8) {
                dataOffset = offset
                break
            }
            let size = patched.subdata(in: (offset + 4)..<(offset + 8)).withUnsafeBytes {
                $0.loadUnaligned(as: UInt32.self).littleEndian
            }
            let next = offset + 8 + Int(size) + (Int(size) & 1)
            guard next > offset else { return nil }
            offset = next
        }
        guard let dataChunkOffset = dataOffset else { return nil }
        let payloadOffset = dataChunkOffset + 8
        let payloadLength = patched.count - payloadOffset
        guard payloadLength > 0 else { return nil }

        var riffSize = UInt32(patched.count - 8).littleEndian
        var dataSize = UInt32(payloadLength).littleEndian
        withUnsafeBytes(of: &riffSize) { patched.replaceSubrange(4..<8, with: $0) }
        withUnsafeBytes(of: &dataSize) { patched.replaceSubrange((dataChunkOffset + 4)..<payloadOffset, with: $0) }

        do {
            try patched.write(to: destination, options: .atomic)
            return payloadLength
        } catch {
            return nil
        }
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
package final class VoiceSession: ObservableObject {
    package var resolve: @MainActor () -> ReviewedRoute? = { nil }
    package var selectedMicrophoneUID: @MainActor () -> String? = { nil }
    package var contextGuard: @MainActor () -> (@MainActor () -> Bool) = { { true } }
    package var onEnd: @MainActor () -> Void = {}
    private var contextWatch: Task<Void, Never>?
    private var validContext: (@MainActor () -> Bool)?
    private var route: ReviewedRoute?
    @Published package private(set) var status = ""
    @Published package private(set) var liveTranscript = ""
    @Published package private(set) var hasSound = false
    @Published private(set) var state = VoiceState()
    @Published private var stoppedActivity: VoiceControlActivity = .idle
    @Published private var pressToken: UUID?

    package init() {}

    package var activity: VoiceControlActivity {
        VoiceControlActivity(phase: state.phase, stopped: stoppedActivity)
    }
    package var isActive: Bool { state.phase != .idle }
    var holdingToTalk: Bool { pressToken != nil }
    private let inputDevice = VoiceInputDeviceMonitor()
    private var take: VoiceTake?
    private var sampling: Task<Void, Never>?
    /// Non-nil only inside the synchronous, reviewed draft callback.
    package private(set) var deliveringTake: VoiceTake?

    package var identifyPointer: ((VoicePointer) -> (any VoicePointerWitness)?)?

    package func currentPointer(
        read: @MainActor () -> VoicePointer? = { VoicePointer.current() },
        now: () -> TimeInterval = { AVAudioTime.seconds(forHostTime: mach_absolute_time()) }
    ) -> (pointer: VoicePointer?, time: TimeInterval) {
        // A slow AX lookup must never shift a pre-cue read into the cue.
        let time = now()
        guard var pointer = read() else { return (nil, time) }
        if let identifyPointer {
            let witness = identifyPointer(pointer)
            // Compare raw samples before attaching the witness. Record a gap on change.
            guard read() == pointer else { return (nil, time) }
            pointer.witness = witness
        }
        return (pointer, time)
    }

    private func startCapture(_ engine: AVAudioEngine, token: UUID) throws {
        // A segment can begin at the first buffer, before the sampling task runs.
        let baseline = currentPointer()
        take = VoiceTake(id: token, baseline: baseline.pointer, at: baseline.time)
        try engine.start()
    }

    private func beginSampling(_ token: UUID) {
        sampling = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.state.id == token, self.state.phase == .recording else { return }
                guard self.validContext?() == true else { return }
                let sample = currentPointer()
                self.take?.sample(sample.pointer, at: sample.time)
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            }
        }
    }

    private var engine: AVAudioEngine?
    private var streamingMicrophone: StreamingMicrophone?
    private var recordingFile: AVAudioFile?
    private var audioConverter: AVAudioConverter?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var directory: URL?
    private var recognition: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    private var worker: Process?
    private var partialWorker: Process?
    private var partialLoop: Task<Void, Never>?
    private var timeout: Task<Void, Never>?
    private var microphoneCheck: Task<Void, Never>?
    private var continuity: MicrophoneContinuity?
    private var requiresWake = false
    private var deliver: (@MainActor (String) -> Void)?
    private var audio: URL? { directory?.appendingPathComponent("command.wav") }

    private var current: Bool {
        route != nil && resolve() == route && validContext?() == true
    }

    func cancel(_ message: String = "", activity: VoiceControlActivity = .idle) {
        hasSound = false
        stoppedActivity = activity
        if validContext != nil { onEnd() }
        contextWatch?.cancel()
        state.cancel()
        route = nil
        validContext = nil
        pressToken = nil
        timeout?.cancel()
        partialLoop?.cancel()
        partialLoop = nil
        if let partialWorker, partialWorker.isRunning { partialWorker.terminate() }
        partialWorker = nil
        microphoneCheck?.cancel()
        microphoneCheck = nil
        inputDevice.stop()
        continuity = nil
        requiresWake = false
        take = nil
        sampling?.cancel()
        sampling = nil
        stopStreamingCapture()
        recognition?.cancel()
        recognition = nil
        recognitionRequest = nil
        recognizer = nil
        if let worker, worker.isRunning { worker.terminate() }
        worker = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
        deliver = nil
        liveTranscript = ""
        status = message
    }

    /// Updates the read-only live preview while speaking. Never delivers or runs an action.
    /// Clears immediately when final text arrives or on Stop.
    package func applyPartialTranscript(_ text: String, token: UUID, isFinal: Bool, segments: [VoiceSegment] = []) {
        guard state.id == token else { return }
        if isFinal {
            liveTranscript = ""
            return
        }
        guard state.phase == .recording || state.phase == .transcribing else { return }
        if SpokenInterrupt.matches(text, isFinal: false) {
            stop()
            return
        }
        if let stabilized = WhisperPartialPreview.stabilize(previous: liveTranscript, candidate: text) {
            if state.phase == .recording {
                let aligned = stabilized == WhisperPartialPreview.normalize(text)
                take?.revise(stabilized, origin: streamingMicrophone?.origin, segments: aligned ? segments : [])
            }
            liveTranscript = stabilized
        }
    }

    private func fail(_ message: String) { cancel(message, activity: .blocked) }

    package func stop() { cancel("Stopped.", activity: .cancelled) }

    package func reset() { cancel() }

    func pressChanged(_ pressing: Bool, deliver: @escaping @MainActor (String) -> Void) {
        if pressing {
            if state.phase == .idle { pressToken = start(requiresWake: false, deliver) }
        } else if let token = pressToken {
            pressToken = nil
            requestReview(token)
        }
    }

    package func beginShortcut(stillHeld: @escaping @MainActor () -> Bool,
                               _ deliver: @escaping @MainActor (String) -> Void) -> UUID? {
        guard let token = start(requiresWake: false, stillHeld: stillHeld, deliver) else { return nil }
        pressToken = token
        return token
    }

    /// An explicit click. A nil hold check asks for microphone and speech permission.
    package func beginClick(_ deliver: @escaping @MainActor (String) -> Void) -> UUID? {
        start(requiresWake: false, stillHeld: nil, deliver)
    }

    package func ownsShortcut(_ token: UUID) -> Bool { state.id == token }

    package func endShortcut(_ token: UUID, review: Bool) {
        guard ownsShortcut(token) else { return }
        if review { requestReview(token) } else { stop() }
    }

    @discardableResult
    func start(requiresWake: Bool, stillHeld: (@MainActor () -> Bool)? = nil,
               _ deliver: @escaping @MainActor (String) -> Void) -> UUID? {
        guard let token = state.begin() else { return nil }
        route = resolve()
        // With no usable route there is nothing to capture. Avoid starting
        // the target watcher or installing the recording's Escape monitor.
        if route != nil {
            validContext = contextGuard()
            contextWatch = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                    guard let self, self.state.id == token else { return }
                    if self.validContext?() != true {
                        self.cancel("The draft or target changed. Record again or keep typing.", activity: .cancelled)
                        return
                    }
                }
            }
        }
        status = route == nil ? "Checking voice setup…" : "Checking permissions…"
        self.deliver = deliver
        self.requiresWake = requiresWake
        Task { await prepareRecording(token, stillHeld: stillHeld) }
        return token
    }

    static func recordingInstruction(requiresWake: Bool, held: Bool) -> String {
        if requiresWake { return "Listening. Say “Canopy” followed by your request, then choose Review transcript." }
        return held ? "Listening. Release to review the transcript."
            : "Listening. Click the microphone again to review your draft."
    }

    private func prepareRecording(_ token: UUID, stillHeld: (@MainActor () -> Bool)?) async {
        guard state.id == token else { return }
        guard let route else {
            return fail("Voice typing needs Apple Speech or verified Whisper. Choose one in Voice settings or keep typing.")
        }
        guard current else { return fail("The draft, voice or target changed. Record again or keep typing.") }
        let language = route.selection.language
        guard Bundle.main.object(forInfoDictionaryKey: "NSMicrophoneUsageDescription") != nil else {
            return fail("Use the bundled Canopy app for voice commands.")
        }
        if route.selection.provider == .apple {
            guard Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") != nil else {
                return fail("Missing speech usage description.")
            }
            let authorized: Bool
            let speechAccess = SFSpeechRecognizer.authorizationStatus()
            if stillHeld == nil, speechAccess == .notDetermined {
                authorized = await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { @Sendable result in
                        continuation.resume(returning: result == .authorized)
                    }
                }
            } else {
                authorized = speechAccess == .authorized
            }
            guard state.id == token else { return }
            guard current else { return stop() }
            guard authorized else {
                return fail(speechAccess == .notDetermined && stillHeld != nil
                    ? "Choose Record with Apple Speech to allow Speech Recognition before using hold to talk."
                    : "Allow Canopy in System Settings under Privacy & Security → Speech Recognition, then try again.")
            }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language.rawValue)),
                  recognizer.isAvailable else { return fail("Apple speech recognition is unavailable.") }
            guard recognizer.supportsOnDeviceRecognition else {
                return fail("On-device Apple Speech is unavailable. Choose Whisper or keep typing.")
            }
            self.recognizer = recognizer
        } else if route.selection.provider != .whisper || route.helper == nil || route.model == nil {
            return fail("The selected Whisper model is unavailable. Check Voice settings or keep typing.")
        }

        let authorized: Bool
        let microphoneAccess = AVCaptureDevice.authorizationStatus(for: .audio)
        if stillHeld == nil, microphoneAccess == .notDetermined {
            authorized = await AVCaptureDevice.requestAccess(for: .audio)
        } else {
            authorized = microphoneAccess == .authorized
        }
        guard state.id == token else { return }
        guard current else { return stop() }
        guard authorized else {
            return fail(microphoneAccess == .notDetermined && stillHeld != nil
                ? "Allow Microphone in Voice settings before using hold to talk."
                : "Allow Canopy in System Settings under Privacy & Security → Microphone, then try again.")
        }
        if let stillHeld, !stillHeld() { return stop() }
        let selectedUID = selectedMicrophoneUID()
        let selectedDeviceID: AudioDeviceID?
        if let selectedUID {
            guard let resolved = VoiceInputDeviceMonitor.inputDevice(forUID: selectedUID) else {
                return fail(VoiceInputDeviceMonitor.selectedUnavailableMessage)
            }
            selectedDeviceID = resolved
            guard inputDevice.start(targetDevice: {
                VoiceInputDeviceMonitor.inputDevice(forUID: selectedUID)
            }, onInterruption: { [weak self] in
                guard let self, self.state.id == token else { return }
                self.fail(VoiceInputDeviceMonitor.interruptionMessage)
            }) else { return fail(VoiceInputDeviceMonitor.selectedUnavailableMessage) }
        } else {
            selectedDeviceID = nil
            guard inputDevice.start(onInterruption: { [weak self] in
                guard let self, self.state.id == token else { return }
                self.fail(VoiceInputDeviceMonitor.interruptionMessage)
            }) else { return fail("No microphone available. Connect a microphone or type your request.") }
        }
        do {
            if let recognizer {
                try beginStreaming(recognizer, token: token, deviceID: selectedDeviceID)
            } else {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(token.uuidString)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                directory = dir
                let fileURL = dir.appendingPathComponent("command.wav")
                try beginWhisperEngineRecording(to: fileURL, token: token, deviceID: selectedDeviceID)
            }
            guard state.advance(token) else { return fail("Could not start the microphone.") }
            beginSampling(token)
            continuity = MicrophoneContinuity(startedAt: ProcessInfo.processInfo.systemUptime)
            if recognizer == nil, let whisper = route.helper, let model = route.model,
               let directory, let audio {
                startWhisperPartialLoop(
                    token: token,
                    whisper: whisper,
                    model: model,
                    languageCode: route.selection.language.whisperCode,
                    directory: directory,
                    audio: audio
                )
            }
            status = Self.recordingInstruction(requiresWake: requiresWake, held: holdingToTalk)
            microphoneCheck = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .milliseconds(100)) } catch { return }
                    guard let self, self.state.id == token, self.state.phase == .recording else { return }
                    guard self.microphoneIsContinuous() else {
                        return self.fail("Microphone interrupted. Record again or type your request.")
                    }
                    let rms = self.streamingMicrophone?.takeLevel() ?? 0
                    let active = VoiceMeter.detectsSound(rms: rms, previouslyActive: self.hasSound)
                    if active != self.hasSound { self.hasSound = active }
                }
            }
            timeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                if self?.state.id == token { self?.fail("Recording limit reached. Try a shorter request.") }
            }
        } catch let error as MicrophoneBindingError {
            fail(error.message)
        } catch { fail("Unable to record. Check the input device.") }
    }

    private struct MicrophoneBindingError: Error {
        let message: String
    }

    private func beginWhisperEngineRecording(to url: URL, token: UUID, deviceID: AudioDeviceID?) throws {
        let engine = AVAudioEngine()
        if let deviceID, !VoiceInputDeviceMonitor.bindInputDevice(deviceID, to: engine) {
            throw MicrophoneBindingError(message: VoiceInputDeviceMonitor.bindingFailedMessage)
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: format, to: outputFormat) else {
            throw CocoaError(.fileReadUnknown)
        }
        let file = try AVAudioFile(
            forWriting: url,
            settings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ],
            commonFormat: .pcmFormatInt16,
            interleaved: false
        )
        let microphone = StreamingMicrophone()
        input.installTap(
            onBus: 0,
            bufferSize: 1024,
            format: format,
            block: microphone.fileTap(converter: converter, outputFormat: outputFormat, file: file)
        )
        self.engine = engine
        streamingMicrophone = microphone
        recordingFile = file
        audioConverter = converter
        try startCapture(engine, token: token)
    }

    private func beginStreaming(_ recognizer: SFSpeechRecognizer, token: UUID, deviceID: AudioDeviceID? = nil) throws {
        let engine = AVAudioEngine()
        if let deviceID {
            guard VoiceInputDeviceMonitor.bindInputDevice(deviceID, to: engine) else {
                throw MicrophoneBindingError(message: VoiceInputDeviceMonitor.bindingFailedMessage)
            }
        }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            throw CocoaError(.fileReadUnknown)
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        let microphone = StreamingMicrophone()
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: microphone.tap(for: request))
        self.engine = engine
        streamingMicrophone = microphone
        recognitionRequest = request
        recognition = recognizer.recognitionTask(with: request) { @Sendable [weak self] result, error in
            let failed = error != nil
            let text = failed ? nil : result?.bestTranscription.formattedString
            let segments = result?.bestTranscription.segments.map {
                VoiceSegment(text: $0.substring, start: $0.timestamp, end: $0.timestamp + $0.duration)
            } ?? []
            if let text, SpokenInterrupt.matches(text, isFinal: result?.isFinal == true) {
                Task { @MainActor in
                    if self?.state.id == token { self?.stop() }
                }
            } else if result?.isFinal == true || failed {
                Task { @MainActor in
                    guard let self, self.state.id == token else { return }
                    if failed {
                        self.fail("Speech recognition failed. Try again or type your request.")
                    } else if self.state.phase == .transcribing {
                        self.complete(token, text, segments)
                    } else {
                        self.fail("Speech recognition ended early. Record again or type your request.")
                    }
                }
            } else if let text {
                Task { @MainActor in
                    self?.applyPartialTranscript(text, token: token, isFinal: false, segments: segments)
                }
            }
        }
        try startCapture(engine, token: token)
    }

    private func stopStreamingCapture() {
        if let engine {
            engine.stop()
            engine.inputNode.removeTap(onBus: 0)
        }
        take?.revise("", origin: streamingMicrophone?.origin, segments: [])
        engine = nil
        streamingMicrophone = nil
        recordingFile = nil
        audioConverter = nil
    }

    private func startWhisperPartialLoop(
        token: UUID,
        whisper: URL,
        model: URL,
        languageCode: String,
        directory: URL,
        audio: URL
    ) {
        partialLoop?.cancel()
        partialLoop = Task { [weak self] in
            var lastBytes = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
                guard let self, self.state.id == token, self.state.phase == .recording, self.current else {
                    return
                }
                if let running = self.partialWorker, running.isRunning {
                    continue
                }
                let snapshotURL = directory.appendingPathComponent("partial.wav")
                let outputPrefix = directory.appendingPathComponent("partial")
                let outputTxt = outputPrefix.appendingPathExtension("txt")
                let outputJSON = outputPrefix.appendingPathExtension("json")
                guard let pcmBytes = WhisperPartialPreview.snapshotWav(from: audio, to: snapshotURL),
                      WhisperPartialPreview.shouldRunWindow(byteCount: pcmBytes, lastByteCount: lastBytes)
                else { continue }
                lastBytes = pcmBytes
                try? FileManager.default.removeItem(at: outputTxt)
                try? FileManager.default.removeItem(at: outputJSON)
                let process = Process()
                process.executableURL = whisper
                process.arguments = WhisperPartialPreview.runArguments(
                    modelPath: model.path,
                    languageCode: languageCode,
                    audioPath: snapshotURL.path,
                    outputPrefix: outputPrefix.path
                )
                process.environment = ProcessInfo.processInfo.environment.filter {
                    ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL"].contains($0.key)
                }
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                process.terminationHandler = { [weak self] proc in
                    // Partial failures fall back cleanly to final-only transcription.
                    let text = proc.terminationStatus == 0
                        ? try? String(contentsOf: outputTxt, encoding: .utf8)
                        : nil
                    let segments = (try? Data(contentsOf: outputJSON)).map(VoiceSegment.whisper) ?? []
                    try? FileManager.default.removeItem(at: outputJSON)
                    try? FileManager.default.removeItem(at: snapshotURL)
                    try? FileManager.default.removeItem(at: outputTxt)
                    Task { @MainActor in
                        guard let self, self.state.id == token else { return }
                        if self.partialWorker === proc { self.partialWorker = nil }
                        if let text {
                            self.applyPartialTranscript(text, token: token, isFinal: false, segments: segments)
                        }
                    }
                }
                self.partialWorker = process
                do {
                    try process.run()
                } catch {
                    self.partialWorker = nil
                    try? FileManager.default.removeItem(at: snapshotURL)
                    return
                }
            }
        }
    }

    private func microphoneIsContinuous() -> Bool {
        let recording = engine?.isRunning ?? false
        let position = streamingMicrophone?.elapsed ?? 0
        return continuity?.isContinuous(recording: recording, position: position,
                                        now: ProcessInfo.processInfo.systemUptime) == true
    }

    func requestReview(_ token: UUID) {
        guard state.id == token else { return }
        if state.phase == .authorizing {
            return cancel("Hold to talk once microphone access is ready.",
                          activity: .cancelled)
        }
        guard state.phase == .recording else { return }
        guard inputDevice.isCurrent, microphoneIsContinuous(), state.advance(token) else {
            return fail("Microphone interrupted. Record again or type your request.")
        }
        guard current else { return stop() }
        hasSound = false
        microphoneCheck?.cancel()
        microphoneCheck = nil
        continuity = nil
        sampling?.cancel()
        sampling = nil
        timeout?.cancel()
        partialLoop?.cancel()
        partialLoop = nil
        if let partialWorker, partialWorker.isRunning { partialWorker.terminate() }
        partialWorker = nil
        status = "Transcribing…"
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            if self?.state.id == token { self?.fail("Speech recognition timed out.") }
        }
        if let recognitionRequest {
            stopStreamingCapture()
            recognitionRequest.endAudio()
        } else if let route, let whisper = route.helper, let model = route.model, let directory, let audio {
            stopStreamingCapture()
            let process = Process()
            process.executableURL = whisper
            let output = directory.appendingPathComponent("transcript")
            process.arguments = WhisperPartialPreview.runArguments(
                modelPath: model.path,
                languageCode: route.selection.language.whisperCode,
                audioPath: audio.path,
                outputPrefix: output.path
            )
            process.environment = ProcessInfo.processInfo.environment.filter {
                ["PATH", "HOME", "TMPDIR", "LANG", "LC_ALL"].contains($0.key)
            }
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { [weak self] process in
                let text = process.terminationStatus == 0
                    ? try? String(contentsOf: output.appendingPathExtension("txt"), encoding: .utf8) : nil
                let json = output.appendingPathExtension("json")
                let segments = (try? Data(contentsOf: json)).map(VoiceSegment.whisper) ?? []
                Task { @MainActor in self?.complete(token, text, segments) }
            }
            worker = process
            do { try process.run() } catch { fail("Could not launch whisper-cli.") }
        } else { fail("Local transcription is unavailable.") }
    }

    private func complete(_ token: UUID, _ text: String?, _ segments: [VoiceSegment]) {
        guard state.id == token, state.phase == .transcribing else { return }
        guard current, inputDevice.isCurrent else { return stop() }
        guard let text else { return fail("Speech recognition failed. Try again or type your request.") }
        switch ReviewedTranscript.interpret(text, requiresWake: requiresWake) {
        case .stop:
            stop()
        case .empty:
            fail("No speech was recognized. Record again or type your request.")
        case .needsWake:
            fail("Start with “Canopy” and record again, or type your request.")
        case .draft(let request):
            guard let command = state.finish(token, final: request) else { return }
            let callback = deliver
            var final = take
            final?.revise(command, origin: take?.origin, segments: segments)
            cancel("Review the written transcript before submitting.", activity: .readyForReview)
            deliveringTake = final
            defer { deliveringTake = nil }
            callback?(command)
        }
    }
}

public struct VoiceControls: View {
    @StateObject private var voice: VoiceSession
    private let shared: Bool
    private let beforeRecording: @MainActor () -> Void
    private let canRecord: @MainActor () -> Bool
    private let onCommand: @MainActor (String) -> Void

    private let onActivityChange: @MainActor (VoiceControlActivity) -> Void

    public init(onActivityChange: @escaping @MainActor (VoiceControlActivity) -> Void = { _ in },
                onCommand: @escaping @MainActor (String) -> Void) {
        let session = VoiceSession()
        session.resolve = { [selection = VoiceSelection(.apple, language: .english)] in
            selection.language.onDevice ? ReviewedRoute(selection: selection) : nil
        }
        _voice = StateObject(wrappedValue: session)
        shared = false
        beforeRecording = {}
        canRecord = { true }
        self.onActivityChange = onActivityChange
        self.onCommand = onCommand
    }

    package init(session: VoiceSession, beforeRecording: @escaping @MainActor () -> Void,
                 canRecord: @escaping @MainActor () -> Bool = { true },
                 onCommand: @escaping @MainActor (String) -> Void) {
        _voice = StateObject(wrappedValue: session)
        shared = true
        self.beforeRecording = beforeRecording
        self.canRecord = canRecord
        self.onActivityChange = { _ in }
        self.onCommand = onCommand
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                if !shared && (voice.state.phase == .idle || voice.holdingToTalk) {
                    Label("Hold to talk", systemImage: "mic")
                        .padding(5)
                        .contentShape(Rectangle())
                        .onLongPressGesture(minimumDuration: 60, perform: {}) { pressing in
                            voice.pressChanged(pressing, deliver: onCommand)
                        }

                }
                if voice.state.phase == .idle {
                    Button {
                        guard canRecord() else { return }
                        beforeRecording()
                        voice.start(requiresWake: true, onCommand)
                    } label: {
                        Label("Record", systemImage: "mic")
                    }.disabled(!canRecord())
                } else {
                    if voice.state.phase == .recording, !voice.holdingToTalk, let token = voice.state.id {
                        Button("Review transcript") { voice.requestReview(token) }
                    }
                    if !shared {
                        Button("Stop", role: .destructive) { voice.stop() }.keyboardShortcut(.cancelAction)
                    }
                }
            }
            if !shared && !voice.status.isEmpty {
                Text(voice.status).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.caption)
        .onChange(of: voice.activity) { _, activity in onActivityChange(activity) }
        .onDisappear {
            guard !shared else { return }
            voice.cancel()
            onActivityChange(.idle)
        }
    }
}
