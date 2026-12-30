import AVFoundation
import CoreAudio
import Foundation
import os

/// Pure-Swift PCM16 24kHz mono converter and RMS audio-level meter for live voice input streaming.
public enum PCM16Resampler {
    public static let targetSampleRate: Double = 24_000.0

    /// Converts normalized float32 samples (`-1.0...1.0`) into little-endian Int16 PCM bytes and returns `(pcmData, rmsLevel)`.
    public static func encodeFloat32ToPCM16(_ samples: [Float]) -> (data: Data, rms: Double) {
        guard !samples.isEmpty else { return (Data(), 0.0) }
        var data = Data(capacity: samples.count * 2)
        var sumSq: Double = 0.0
        for s in samples {
            let finite = s.isFinite ? s : 0.0
            let clamped = max(-1.0, min(1.0, finite))
            sumSq += Double(clamped * clamped)
            var int16 = Int16((clamped * 32767.0).rounded()).littleEndian
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        let rms = min(1.0, sqrt(sumSq / Double(samples.count)) * 3.0)
        return (data, rms)
    }

    /// Downsamples mono float32 audio from `sourceRate` to `targetRate` via linear interpolation.
    public static func resampleMono(_ samples: [Float], from sourceRate: Double, to targetRate: Double = targetSampleRate) -> [Float] {
        guard !samples.isEmpty, sourceRate > 0, targetRate > 0 else { return [] }
        if abs(sourceRate - targetRate) < 1.0 { return samples }
        let ratio = sourceRate / targetRate
        let outCount = max(1, Int(Double(samples.count) / ratio))
        var out = [Float](repeating: 0, count: outCount)
        for i in 0..<outCount {
            let srcPos = Double(i) * ratio
            let lo = min(samples.count - 1, Int(srcPos))
            let hi = min(samples.count - 1, lo + 1)
            let frac = Float(srcPos - Double(lo))
            out[i] = samples[lo] * (1.0 - frac) + samples[hi] * frac
        }
        return out
    }
}

/// Architectural guardrail: Canopy is strictly audio-input-only; all model replies are written.
public enum AudioOutputPolicy {
    public static let isAudioOutputEnabled: Bool = false
    public static let rejectionReason: String = "Canopy is audio-input-only; model audio playback is disabled."
}

public enum AudioOutputGuardError: Error, Sendable, Equatable {
    case audioOutputDisabled
}

/// Generation-tagged, input-only PCM16 audio chunk held in volatile memory until drained or purged.
public struct AudioCaptureChunk: Sendable, Equatable {
    public let seq: UInt32
    /// Assigned before resampling and either actor hop, independently of wire order.
    public let tapSequence: UInt64
    public let generation: UInt64
    public let pcm16: Data
    public let rms: Double
    public let timestamp: Double
    /// First input frame, before resampling or either main-actor hop.
    public let captureStart: ContinuousClock.Instant?
    public let isInputOnly: Bool

    public init(
        seq: UInt32,
        generation: UInt64,
        pcm16: Data,
        rms: Double,
        timestamp: Double = Date().timeIntervalSince1970,
        captureStart: ContinuousClock.Instant? = nil,
        tapSequence: UInt64? = nil
    ) {
        self.seq = seq
        self.tapSequence = tapSequence ?? UInt64(seq)
        self.generation = generation
        self.pcm16 = pcm16
        self.rms = rms
        self.timestamp = timestamp
        self.captureStart = captureStart
        self.isInputOnly = true
    }
}

/// Bounded volatile buffer for microphone PCM16 chunks with coalescing drop-oldest
/// under backpressure, generation validation, and instant byte-wipe on Stop/revocation.
public struct BoundedAudioChunkBuffer: Sendable {
    public let maxChunks: Int
    public let maxBytes: Int
    public private(set) var generation: UInt64 = 0
    public private(set) var isRevoked: Bool = false
    public private(set) var nextSeq: UInt32 = 0
    public private(set) var droppedSupersededCount: Int = 0
    public private(set) var droppedStaleGenerationCount: Int = 0
    public private(set) var purgedChunksCount: Int = 0
    public private(set) var purgedBytesCount: Int = 0

    private var chunks: [AudioCaptureChunk] = []
    private var bufferedBytes: Int = 0

    public init(maxChunks: Int = 16, maxBytes: Int = 192_000) {
        self.maxChunks = max(1, maxChunks)
        self.maxBytes = max(2, maxBytes)
    }

    public var count: Int { chunks.count }
    public var totalBufferedBytes: Int { bufferedBytes }
    public var isEmpty: Bool { chunks.isEmpty }

    @discardableResult
    public mutating func push(
        pcm16: Data,
        rms: Double,
        timestamp: Double = Date().timeIntervalSince1970,
        generation explicitGeneration: UInt64? = nil,
        captureStart: ContinuousClock.Instant? = nil,
        tapSequence: UInt64? = nil
    ) -> AudioCaptureChunk? {
        guard !isRevoked else { return nil }
        if let explicitGeneration, explicitGeneration != generation {
            droppedStaleGenerationCount += 1
            return nil
        }
        guard !pcm16.isEmpty, pcm16.count % 2 == 0 else { return nil }
        guard pcm16.count <= maxBytes else {
            droppedSupersededCount += 1
            return nil
        }

        while !chunks.isEmpty && (chunks.count >= maxChunks || bufferedBytes + pcm16.count > maxBytes) {
            let dropped = chunks.removeFirst()
            bufferedBytes = max(0, bufferedBytes - dropped.pcm16.count)
            droppedSupersededCount += 1
        }

        nextSeq &+= 1
        if nextSeq == 0 { nextSeq = 1 }
        let chunk = AudioCaptureChunk(
            seq: nextSeq,
            generation: generation,
            pcm16: pcm16,
            rms: rms,
            timestamp: timestamp,
            captureStart: captureStart, tapSequence: tapSequence
        )
        chunks.append(chunk)
        bufferedBytes += pcm16.count
        return chunk
    }

    public mutating func drainCurrent() -> [AudioCaptureChunk] {
        guard !isRevoked else {
            _ = wipeQueue()
            return []
        }
        let valid = chunks.filter { $0.generation == generation }
        droppedStaleGenerationCount += chunks.count - valid.count
        chunks.removeAll(keepingCapacity: false)
        bufferedBytes = 0
        return valid
    }

    @discardableResult
    public mutating func revokeAndPurge() -> (generation: UInt64, purgedChunks: Int, purgedBytes: Int) {
        isRevoked = true
        generation &+= 1
        let wiped = wipeQueue()
        purgedChunksCount += wiped.chunks
        purgedBytesCount += wiped.bytes
        return (generation, wiped.chunks, wiped.bytes)
    }

    @discardableResult
    public mutating func purge() -> (purgedChunks: Int, purgedBytes: Int) {
        let wiped = wipeQueue()
        purgedChunksCount += wiped.chunks
        purgedBytesCount += wiped.bytes
        return (purgedChunks: wiped.chunks, purgedBytes: wiped.bytes)
    }

    @discardableResult
    public mutating func resetForNewSession() -> UInt64 {
        isRevoked = false
        generation &+= 1
        _ = wipeQueue()
        return generation
    }

    private mutating func wipeQueue() -> (chunks: Int, bytes: Int) {
        let count = chunks.count
        let bytes = bufferedBytes
        while !chunks.isEmpty {
            var dropped = chunks.removeLast().pcm16
            if !dropped.isEmpty {
                dropped.resetBytes(in: 0..<dropped.count)
            }
            dropped.removeAll(keepingCapacity: false)
        }
        chunks.removeAll(keepingCapacity: false)
        bufferedBytes = 0
        return (count, bytes)
    }
}

/// Captures live microphone audio via `AVAudioEngine` (24kHz mono PCM16).
///
/// The capture engine has no output path. All playback attempts are rejected.
@MainActor
public final class AudioCaptureStreamer {
    public enum DriverProvenance: String, Codable, Sendable {
        case unknown
        case avAudioEngine = "av-audio-engine"
        case offlineSubmitted = "offline-submitted"
    }

    public static let audioOutputEnabled: Bool = AudioOutputPolicy.isAudioOutputEnabled

    private var engine: AVAudioEngine?
    private var isCapturing = false
    private var seq: UInt32 = 0

    public private(set) var inputBuffer: BoundedAudioChunkBuffer
    public private(set) var blockedPlaybackAttempts: Int = 0
    public private(set) var blockedPlaybackBytes: Int = 0
    public private(set) var driverProvenance: DriverProvenance = .unknown

    public var generation: UInt64 { inputBuffer.generation }
    public var isRevoked: Bool { inputBuffer.isRevoked }

    public init(maxBufferedChunks: Int = 16, maxBufferedBytes: Int = 192_000) {
        self.inputBuffer = BoundedAudioChunkBuffer(maxChunks: maxBufferedChunks, maxBytes: maxBufferedBytes)
    }

    // Anchor host ticks to ContinuousClock at the tap. A late callback must
    // never make the first frame newer, nor can it start later than one full
    // input buffer before the tap. Do not subtract the duration twice.
    nonisolated static func captureStart(at tap: ContinuousClock.Instant, hostNow: UInt64,
                                         firstFrame: UInt64?, frames: Int, sampleRate: Double) -> ContinuousClock.Instant? {
        guard let firstFrame, firstFrame > 0, firstFrame <= hostNow,
              frames > 0, sampleRate.isFinite, sampleRate > 0 else { return nil }
        let age = AVAudioTime.seconds(forHostTime: hostNow - firstFrame)
        let duration = Double(frames) / sampleRate
        guard duration.isFinite else { return nil }
        return tap - .seconds(max(age, duration))
    }

    public func startMicrophone(
        preferredDeviceID: AudioDeviceID? = nil,
        onChunk: @escaping @Sendable (Data, UInt32, Double) -> Void
    ) throws {
        try startMicrophone(preferredDeviceID: preferredDeviceID) { chunk in
            onChunk(chunk.pcm16, chunk.seq, chunk.rms)
        }
    }

    public func startMicrophone(
        preferredDeviceID: AudioDeviceID? = nil,
        onTaggedChunk: @escaping @Sendable (AudioCaptureChunk) -> Void
    ) throws {
        guard !isCapturing else { return }
        // Create a fresh engine per session so clearing a previous microphone choice
        // never keeps recording from the previously bound CoreAudio input unit.
        let sessionEngine = AVAudioEngine()
        let input = sessionEngine.inputNode
        try Self.verifyPreferredDeviceBinding(preferredDeviceID) { target in
            guard target != kAudioObjectUnknown,
                  let audioUnit = input.audioUnit else { return .unavailable }
            var device = target
            let size = UInt32(MemoryLayout<AudioDeviceID>.size)
            guard AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &device,
                size
            ) == noErr else { return .setFailed }
            var actual = AudioDeviceID(kAudioObjectUnknown)
            var actualSize = size
            guard AudioUnitGetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &actual,
                &actualSize
            ) == noErr else { return .unconfirmed }
            return .bound(actual)
        }
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0 else {
            throw BrainProtocolError.invalidEnvelope("No active microphone input device available")
        }

        let sessionGeneration = inputBuffer.resetForNewSession()
        let sourceRate = inputFormat.sampleRate
        let tapCounter = OSAllocatedUnfairLock(initialState: UInt64(0))
        input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, time in
            let ordinal = tapCounter.withLock { value in
                value &+= 1
                return value
            }
            let tap = ContinuousClock.now
            let hostNow = mach_absolute_time()
            let frameCount = Int(buffer.frameLength)
            guard let start = Self.captureStart(at: tap, hostNow: hostNow,
                firstFrame: time.isHostTimeValid ? time.hostTime : nil,
                frames: frameCount, sampleRate: sourceRate),
                let channelData = buffer.floatChannelData?[0] else { return }
            let mono = Array(UnsafeBufferPointer(start: channelData, count: frameCount))
            let resampled = PCM16Resampler.resampleMono(mono, from: sourceRate)
            let (pcm, rms) = PCM16Resampler.encodeFloat32ToPCM16(resampled)
            guard !pcm.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard !self.isRevoked, self.generation == sessionGeneration else { return }
                guard let chunk = self.inputBuffer.push(
                    pcm16: pcm,
                    rms: rms,
                    generation: sessionGeneration,
                    captureStart: start, tapSequence: ordinal
                ) else { return }
                self.seq = chunk.seq
                onTaggedChunk(chunk)
            }
        }

        sessionEngine.prepare()
        do {
            try sessionEngine.start()
            engine = sessionEngine
            isCapturing = true
            driverProvenance = .avAudioEngine
        } catch {
            input.removeTap(onBus: 0)
            sessionEngine.stop()
            engine = nil
            _ = inputBuffer.revokeAndPurge()
            throw error
        }
    }

    /// Submits a PCM16 input chunk into the volatile buffer (useful for deterministic offline testing).
    @discardableResult
    public func submitInputChunk(
        pcm16: Data,
        rms: Double = 0.0,
        timestamp: Double = Date().timeIntervalSince1970,
        generation explicitGeneration: UInt64? = nil
    ) -> AudioCaptureChunk? {
        if !isCapturing { driverProvenance = .offlineSubmitted }
        guard let chunk = inputBuffer.push(
            pcm16: pcm16,
            rms: rms,
            timestamp: timestamp,
            generation: explicitGeneration
        ) else { return nil }
        seq = chunk.seq
        return chunk
    }

    /// Drains all current-generation microphone input chunks and clears the volatile buffer.
    public func drainInputChunks() -> [AudioCaptureChunk] {
        inputBuffer.drainCurrent()
    }

    package enum DeviceBindOutcome: Equatable {
        case unavailable, setFailed, unconfirmed
        case bound(AudioDeviceID)
    }

    package static func verifyPreferredDeviceBinding(
        _ preferredDeviceID: AudioDeviceID?,
        bind: (AudioDeviceID) -> DeviceBindOutcome
    ) throws {
        guard let preferredDeviceID else { return }
        switch bind(preferredDeviceID) {
        case .unavailable:
            throw BrainProtocolError.invalidEnvelope("Saved microphone is unavailable. Connect it or choose another in Settings.")
        case .setFailed:
            throw BrainProtocolError.invalidEnvelope("Could not switch to the selected microphone. Choose another in Settings.")
        case .unconfirmed:
            throw BrainProtocolError.invalidEnvelope("Could not confirm the selected microphone. Choose another in Settings.")
        case .bound(let actual):
            guard actual == preferredDeviceID else {
                throw BrainProtocolError.invalidEnvelope("Could not confirm the selected microphone. Choose another in Settings.")
            }
        }
    }

    /// Explicitly rejects any model audio playback attempt (audio is input-only).
    @discardableResult
    public func attemptAudioOutput(pcm16: Data) -> Result<Void, AudioOutputGuardError> {
        blockedPlaybackAttempts += 1
        blockedPlaybackBytes += pcm16.count
        return .failure(.audioOutputDisabled)
    }

    /// Immediately revokes the active generation, stops microphone capture, and wipes volatile PCM buffers.
    @discardableResult
    public func revokeAndPurge() -> (generation: UInt64, purgedChunks: Int, purgedBytes: Int) {
        let purged = inputBuffer.revokeAndPurge()
        if let engine {
            if isCapturing {
                engine.inputNode.removeTap(onBus: 0)
                isCapturing = false
            }
            if engine.isRunning {
                engine.stop()
            }
            self.engine = nil
        } else {
            isCapturing = false
        }
        return purged
    }

    public func stop() {
        _ = revokeAndPurge()
    }
}
