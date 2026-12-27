import CanopyBrainClient
import Foundation

/// Only levels, packet numbers and monotonic time. No second tap or audio buffer.
struct LocalVoicePause {
    private var floor = 0.02
    private var samples = 0
    private var previous: ContinuousClock.Instant?
    private var cooldown: ContinuousClock.Instant?
    private var latest: UInt32 = 0
    private var onset: UInt32?
    private var parked: UInt32?
    private var consumed: UInt32 = 0

    mutating func startRecording() {
        let until = cooldown
        self = Self()
        cooldown = until
    }

    mutating func observe(_ level: Double, samples count: Int, seq: UInt32,
                          running: Bool, now: ContinuousClock.Instant) -> Bool {
        guard seq > latest else { return false }
        if seq != latest &+ 1 || previous.map({ now - $0 > .milliseconds(200) }) == true {
            samples = 0
        }
        latest = seq
        previous = now
        guard level.isFinite, (0...1).contains(level), count > 0 else {
            samples = 0
            return false
        }
        // The capture meter is 3x RMS. Learn room/playback levels while idle
        // or below threshold, without learning away a new speaker mid-task.
        let threshold = max(0.10, floor * 2.5)
        guard running, level >= threshold, cooldown.map({ now >= $0 }) ?? true else {
            floor += 0.08 * (level - floor)
            samples = 0
            return false
        }
        // Require 120 ms of contiguous audio across multiple callbacks. A tap
        // or one delayed buffer is insufficient. Debounce across quick resumes.
        let minimum = Int(PCM16Resampler.targetSampleRate * 0.12)
        let sustained = samples > 0 && samples + count >= minimum
        samples += count
        guard sustained else { return false }
        samples = 0
        cooldown = now + .milliseconds(1500)
        onset = seq
        return true
    }

    mutating func park() { parked = latest }

    mutating func accepts(_ packets: ClosedRange<UInt32>?, resume: Bool) -> Bool {
        // Brain can pause first. Even then, Resume must start after the
        // checkpoint was offered. A correction can span the local onset.
        guard let parked, parked > 0 else { return onset == nil }
        guard let packets, packets.upperBound >= (onset ?? 1), packets.upperBound <= latest,
              packets.lowerBound > consumed,
              !resume || packets.lowerBound > parked else { return false }
        consumed = packets.upperBound
        return true
    }
}

extension LiveSessionController {
    func observeVoiceLevel(_ level: Double, samples: Int, seq: UInt32, now: ContinuousClock.Instant,
                           requestPause: @escaping @MainActor (BrainConnection) async throws -> Void = {
                               try await $0.pauseTask()
                           }) {
        guard isLiveStreaming, liveAudioIsCurrent(at: now), let conn = connection else { return }
        // A live stroke plan consumes command-bound speech to revise its
        // remaining points. Queued drawings and ordinary drags still pause.
        let running = isRunning && admitsLiveCorrections && correctionPhase == .idle
            && authority?.isActive == true && !admitsInFlightStrokeRevision
        guard localVoicePause.observe(level, samples: samples, seq: seq, running: running, now: now) else { return }
        beginLiveCorrection(on: conn, at: now)
        // Never wait for transport before fencing writes. Even a failed send
        // leaves the local deadline armed and cannot restore authority.
        Task { [weak self] in
            guard self?.connection === conn, self?.correctionPhase == .draining else { return }
            try? await requestPause(conn)
        }
    }
}
