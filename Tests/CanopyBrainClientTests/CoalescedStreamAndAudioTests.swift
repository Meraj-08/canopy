import AVFoundation
import CoreGraphics
import CoreAudio
import Foundation
import Testing
@testable import CanopyBrainClient

@Suite("Coalesced Frame Pipeline & Audio-Input-Only Streamer")
struct CoalescedStreamAndAudioTests {
    private func makeTestImage(luma: UInt8) -> CGImage? {
        let width = 32
        let height = 32
        var bytes = [UInt8](repeating: luma, count: width * height * 4)
        for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        return bytes.withUnsafeMutableBytes { ptr in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            return ctx.makeImage()
        }
    }

    @Test func frameBufferCoalescesSupersededFramesUnderBackpressure() {
        var buffer = CoalescedFrameBuffer(maxBufferedFrames: 2)
        for seq: UInt32 in 1...5 {
            let accepted = buffer.enqueue(seq: seq, jpeg: Data("frame-\(seq)".utf8), timestamp: Double(seq))
            #expect(accepted != nil)
            #expect(accepted?.generation == 0)
        }

        #expect(buffer.pendingCount == 2)
        #expect(buffer.droppedSupersededCount == 3)

        let latest = buffer.popLatest()
        #expect(latest?.seq == 5)
        #expect(latest?.jpeg == Data("frame-5".utf8))
        #expect(buffer.pendingCount == 0)
        #expect(buffer.droppedSupersededCount == 4)
    }

    @Test func frameBufferRejectsStaleGenerationAndPurgesOnRevocation() {
        var buffer = CoalescedFrameBuffer(maxBufferedFrames: 3)
        let gen0 = buffer.generation
        #expect(buffer.enqueue(seq: 1, jpeg: Data([0xFF, 0xD8, 0x01]), generation: gen0) != nil)
        #expect(buffer.enqueue(seq: 2, jpeg: Data([0xFF, 0xD8, 0x02]), generation: gen0) != nil)

        let advanced = buffer.advanceGeneration()
        #expect(advanced.generation == gen0 + 1)
        #expect(advanced.droppedFrames == 2)
        #expect(buffer.pendingCount == 0)

        // Old generation frame must be rejected
        #expect(buffer.enqueue(seq: 3, jpeg: Data([0xFF, 0xD8, 0x03]), generation: gen0) == nil)
        #expect(buffer.droppedStaleGenerationCount == 3)

        // Enqueue on current generation, then revoke and purge
        #expect(buffer.enqueue(seq: 4, jpeg: Data([0xFF, 0xD8, 0x04]), generation: advanced.generation) != nil)
        #expect(buffer.pendingCount == 1)

        let revoked = buffer.purgeAndRevoke()
        #expect(revoked.purgedFrames == 1)
        #expect(revoked.generation > advanced.generation)
        #expect(buffer.isRevoked)
        #expect(buffer.pendingCount == 0)
        #expect(buffer.purgedOnRevocationCount == 1)

        // Post-revocation frames are rejected until resume
        #expect(buffer.enqueue(seq: 5, jpeg: Data([0xFF, 0xD8, 0x05])) == nil)
        #expect(buffer.popLatest() == nil)

        let resumedGen = buffer.resume(newGeneration: true)
        #expect(resumedGen > revoked.generation)
        #expect(!buffer.isRevoked)
        #expect(buffer.enqueue(seq: 6, jpeg: Data([0xFF, 0xD8, 0x06]), generation: resumedGen) != nil)
    }

    @Test func screenFramePipelineGenerationTaggingPrivacyPurgeAndRevocation() async throws {
        let config = CaptureEncodingConfig(maxDimensionPx: 320, diffThreshold: 0.01, minIntervalSeconds: 0.0, maxBufferedFrames: 1)
        let pipeline = ScreenFramePipeline(config: config)
        let img1 = try #require(makeTestImage(luma: 40))
        let img2 = try #require(makeTestImage(luma: 210))

        let gen0 = await pipeline.generation
        let f1 = await pipeline.processTagged(image: img1, timestamp: 1.0, force: true)
        #expect(f1?.generation == gen0)

        let f2 = await pipeline.processTagged(image: img2, timestamp: 2.0, force: true)
        #expect(f2?.generation == gen0)

        let statsAfterCoalesce = await pipeline.bufferStats()
        #expect(statsAfterCoalesce.pendingCount == 1)
        #expect(statsAfterCoalesce.droppedSuperseded == 1)

        // Privacy filter update advances generation and purges queued frames
        await pipeline.updatePrivacyFilter(CapturePrivacyFilter(targetAppBundleID: "com.apple.Notes"))
        let statsAfterPrivacy = await pipeline.bufferStats()
        #expect(statsAfterPrivacy.generation > gen0)
        #expect(statsAfterPrivacy.pendingCount == 0)

        // Stale frame from gen0 is rejected
        let stale = await pipeline.submitEncodedFrame(seq: 99, jpeg: Data([1, 2, 3]), generation: gen0)
        #expect(stale == nil)

        // Current generation frame works, then revokeAndPurge wipes volatile storage
        let activeGen = statsAfterPrivacy.generation
        #expect(await pipeline.submitEncodedFrame(seq: 10, jpeg: Data([0xAA, 0xBB]), generation: activeGen) != nil)
        let purged = await pipeline.revokeAndPurge()
        #expect(purged.purgedFrames == 1)
        #expect(purged.generation > activeGen)
        #expect(await pipeline.process(image: img1, timestamp: 3.0, force: true) == nil)
        #expect(await pipeline.processTagged(image: img2, timestamp: 4.0, force: true) == nil)
        #expect(await pipeline.drainLatestFrame() == nil)

        let resumedGen = await pipeline.resetForNewSession()
        #expect(resumedGen > purged.generation)
        let f3 = await pipeline.processTagged(image: img1, timestamp: 5.0, force: true)
        #expect(f3?.generation == resumedGen)
    }

    @Test func audioChunkBufferCoalescesAndPurgesOnRevocation() {
        var buffer = BoundedAudioChunkBuffer(maxChunks: 2, maxBytes: 8)
        let gen0 = buffer.generation

        // Reject empty and odd-length PCM16
        #expect(buffer.push(pcm16: Data(), rms: 0.1) == nil)
        #expect(buffer.push(pcm16: Data([0x01, 0x02, 0x03]), rms: 0.1) == nil)

        let c1 = buffer.push(pcm16: Data([1, 0, 2, 0]), rms: 0.2)
        let c2 = buffer.push(pcm16: Data([3, 0, 4, 0]), rms: 0.3)
        let c3 = buffer.push(pcm16: Data([5, 0, 6, 0]), rms: 0.4)
        #expect(c1?.isInputOnly == true)
        #expect(c2?.generation == gen0)
        #expect(c3?.seq == 3)
        #expect(buffer.count == 2)
        #expect(buffer.totalBufferedBytes == 8)
        #expect(buffer.droppedSupersededCount == 1)

        // Revoke purges all volatile PCM bytes immediately
        let purged = buffer.revokeAndPurge()
        #expect(purged.purgedChunks == 2)
        #expect(purged.purgedBytes == 8)
        #expect(buffer.isEmpty)
        #expect(buffer.totalBufferedBytes == 0)
        #expect(buffer.isRevoked)

        // Post-revocation and stale-generation pushes rejected
        #expect(buffer.push(pcm16: Data([7, 0, 8, 0]), rms: 0.2) == nil)
        let newGen = buffer.resetForNewSession()
        #expect(newGen > purged.generation)
        #expect(buffer.push(pcm16: Data([9, 0, 10, 0]), rms: 0.2, generation: gen0) == nil)
        #expect(buffer.droppedStaleGenerationCount == 1)
    }

    @Test @MainActor func audioCaptureStreamerEnforcesInputOnlyAndPurgesOnStop() {
        #expect(AudioOutputPolicy.isAudioOutputEnabled == false)
        #expect(AudioCaptureStreamer.audioOutputEnabled == false)

        let streamer = AudioCaptureStreamer(maxBufferedChunks: 4, maxBufferedBytes: 64)
        let modelAudio = Data([0x10, 0x20, 0x30, 0x40])

        for _ in 0..<2 {
            let result = streamer.attemptAudioOutput(pcm16: modelAudio)
            if case .failure(let error) = result {
                #expect(error == .audioOutputDisabled)
            } else {
                Issue.record("Expected audioOutputDisabled failure")
            }
        }
        #expect(streamer.blockedPlaybackAttempts == 2)
        #expect(streamer.blockedPlaybackBytes == 8)

        let chunk = streamer.submitInputChunk(pcm16: Data([0x01, 0x00, 0x02, 0x00]), rms: 0.25)
        #expect(chunk != nil)
        #expect(chunk?.isInputOnly == true)
        #expect(streamer.inputBuffer.count == 1)

        streamer.stop()
        #expect(streamer.isRevoked)
        #expect(streamer.inputBuffer.isEmpty)
        #expect(streamer.inputBuffer.totalBufferedBytes == 0)
        #expect(streamer.drainInputChunks().isEmpty)
    }

    @Test func tapTimeSurvivesResamplingAndQueuedDelivery() throws {
        let tap = ContinuousClock.now
        let host = AVAudioTime.hostTime(forSeconds: 10)
        for rate in [24_000.0, 44_100.0, 48_000.0] {
            let frames = Int(rate / 10)
            let start = try #require(AudioCaptureStreamer.captureStart(at: tap, hostNow: host,
                firstFrame: host, frames: frames, sampleRate: rate))
            #expect(tap - start == .milliseconds(100))
            let samples = PCM16Resampler.resampleMono(Array(repeating: 0, count: frames), from: rate)
            let (pcm, rms) = PCM16Resampler.encodeFloat32ToPCM16(samples)
            #expect(pcm.count == 4_800)
            var buffer = BoundedAudioChunkBuffer()
            let chunk = buffer.push(pcm16: pcm, rms: rms, captureStart: start)
            #expect(chunk?.captureStart == start)
            #expect(buffer.drainCurrent().first?.captureStart == start)
        }
        // Already delayed at the tap. The host time names the first frame.
        let early = try #require(AudioCaptureStreamer.captureStart(at: tap, hostNow: host,
            firstFrame: AVAudioTime.hostTime(forSeconds: 9), frames: 4800, sampleRate: 48_000))
        #expect(tap - early > .milliseconds(999) && tap - early < .milliseconds(1001))
        for invalid in [nil, 0, host + 1] {
            #expect(AudioCaptureStreamer.captureStart(at: tap, hostNow: host,
                firstFrame: invalid, frames: 4800, sampleRate: 48_000) == nil)
        }
    }

    @Test func resamplerHandlesNonFiniteSamplesSafely() {
        let (pcm, rms) = PCM16Resampler.encodeFloat32ToPCM16([.nan, .infinity, -.infinity, 0.0])
        #expect(pcm.count == 8)
        #expect(rms == 0.0)
        #expect(pcm == Data(repeating: 0, count: 8))
    }

    @Test @MainActor func microphoneBindingSequenceSwitchesToDefaultAndFailsClosed() throws {
        var boundCalls: [AudioDeviceID] = []
        // 1. USB mic selected -> bound & confirmed.
        try AudioCaptureStreamer.verifyPreferredDeviceBinding(42) { id in
            boundCalls.append(id)
            return .bound(id)
        }
        #expect(boundCalls == [42])

        // 2. Stop, switch to System default (nil) -> does not re-bind stale USB mic 42.
        try AudioCaptureStreamer.verifyPreferredDeviceBinding(nil) { id in
            boundCalls.append(id)
            return .bound(id)
        }
        #expect(boundCalls == [42])

        // 3. Mismatched binding fails closed with plain message.
        do {
            try AudioCaptureStreamer.verifyPreferredDeviceBinding(42) { _ in .bound(10) }
            Issue.record("Expected binding mismatch to throw")
        } catch let error as BrainProtocolError {
            #expect(error == .invalidEnvelope("Could not confirm the selected microphone. Choose another in Settings."))
        }

        // 4. Unplugged USB mic fails closed.
        do {
            try AudioCaptureStreamer.verifyPreferredDeviceBinding(42) { _ in .unavailable }
            Issue.record("Expected unavailable device to throw")
        } catch let error as BrainProtocolError {
            #expect(error == .invalidEnvelope("Saved microphone is unavailable. Connect it or choose another in Settings."))
        }
    }
}
