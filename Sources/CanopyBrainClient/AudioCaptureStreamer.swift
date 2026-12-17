import AVFoundation
import Foundation

/// Pure-Swift PCM16 24kHz mono converter and RMS audio-level meter for live voice streaming.
public enum PCM16Resampler {
    public static let targetSampleRate: Double = 24_000.0

    /// Converts normalized float32 samples (`-1.0...1.0`) into little-endian Int16 PCM bytes and returns `(pcmData, rmsLevel)`.
    public static func encodeFloat32ToPCM16(_ samples: [Float]) -> (data: Data, rms: Double) {
        guard !samples.isEmpty else { return (Data(), 0.0) }
        var data = Data(capacity: samples.count * 2)
        var sumSq: Double = 0.0
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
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

/// Captures live microphone audio via `AVAudioEngine` (24kHz mono PCM16) and plays incoming voice chunks.
@MainActor
public final class AudioCaptureStreamer {
    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private var isCapturing = false
    private var playbackAttached = false
    private var seq: UInt32 = 0

    public init() {}

    public func startMicrophone(
        onChunk: @escaping @Sendable (Data, UInt32, Double) -> Void
    ) throws {
        guard !isCapturing else { return }
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0 else {
            throw BrainProtocolError.invalidEnvelope("No active microphone input device available")
        }

        let sourceRate = inputFormat.sampleRate
        input.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) { [weak self] buffer, _ in
            guard let channelData = buffer.floatChannelData?[0] else { return }
            let frameCount = Int(buffer.frameLength)
            let mono = Array(UnsafeBufferPointer(start: channelData, count: frameCount))
            let resampled = PCM16Resampler.resampleMono(mono, from: sourceRate)
            let (pcm, rms) = PCM16Resampler.encodeFloat32ToPCM16(resampled)
            guard !pcm.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.seq &+= 1
                onChunk(pcm, self.seq, rms)
            }
        }

        engine.prepare()
        do {
            try engine.start()
            isCapturing = true
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
    }

    public func playVoiceOut(pcm16: Data) {
        guard pcm16.count >= 2 else { return }
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: PCM16Resampler.targetSampleRate,
            channels: 1,
            interleaved: false
        ) else { return }

        if !playbackAttached {
            engine.attach(playerNode)
            engine.connect(playerNode, to: engine.mainMixerNode, format: format)
            playbackAttached = true
        }
        if !engine.isRunning {
            try? engine.start()
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }

        let sampleCount = pcm16.count / 2
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sampleCount)),
              let dst = buffer.floatChannelData?[0] else { return }
        buffer.frameLength = AVAudioFrameCount(sampleCount)

        pcm16.withUnsafeBytes { raw in
            let ints = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                dst[i] = Float(Int16(littleEndian: ints[i])) / 32768.0
            }
        }
        playerNode.scheduleBuffer(buffer, completionHandler: nil)
    }

    public func stop() {
        if isCapturing {
            engine.inputNode.removeTap(onBus: 0)
            isCapturing = false
        }
        if playbackAttached {
            playerNode.stop()
        }
        if engine.isRunning {
            engine.stop()
        }
    }
}
