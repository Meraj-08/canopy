import CanopyBrainClient
import Foundation

/// Only levels, packet numbers and monotonic time. No second tap or audio buffer.
struct LocalVoicePause {
    private var floor = 0.02
    private var samples = 0
    private var runStart: UInt32?
    private var pending: UInt32?
    private var usedForRevision = false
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

    private mutating func resetSpeech() {
        samples = 0
        runStart = nil
        pending = nil
        usedForRevision = false
    }

    mutating func consumeStrokeSpeech(through last: UInt32?) {
        // A delayed revision can arrive after a new loud run has started.
        guard let last, let runStart, runStart <= last, last <= latest else { return }
        pending = nil
        usedForRevision = true
    }

    mutating func observe(_ level: Double, samples count: Int, seq: UInt32,
                          running: Bool, deferring: Bool = false, now: ContinuousClock.Instant) -> Bool {
        guard seq > latest else { return false }
        if seq != latest &+ 1 || previous.map({ now - $0 > .milliseconds(200) }) == true {
            resetSpeech()
        }
        latest = seq
        previous = now
        guard level.isFinite, (0...1).contains(level), count > 0 else {
            resetSpeech()
            return false
        }
        // The capture meter is 3x RMS. Learn room/playback levels while idle
        // or below threshold, without learning away a new speaker mid-task.
        let threshold = max(0.10, floor * 2.5)
        guard running, level >= threshold else {
            floor += 0.08 * (level - floor)
            resetSpeech()
            return false
        }
        // Cooldown suppresses repeat triggers. Speech during a quick Resume
        // must not become the ambient level for the next action.
        if let cooldown, now < cooldown {
            resetSpeech()
            return false
        }
        guard !usedForRevision else { return false }
        // Require 120 ms of contiguous audio across multiple callbacks. A tap
        // or one delayed buffer is insufficient. Debounce across quick resumes.
        let minimum = Int(PCM16Resampler.targetSampleRate * 0.12)
        let sustained = samples > 0 && samples + count >= minimum
        if samples == 0 { runStart = seq }
        samples += count
        guard sustained else { return false }
        if pending == nil { pending = seq }
        return deferring || trigger(at: now)
    }

    mutating func trigger(at now: ContinuousClock.Instant) -> Bool {
        guard let pending, let previous, now - previous <= .milliseconds(200) else { return false }
        onset = pending
        resetSpeech()
        cooldown = now + .milliseconds(1500)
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
        let running = isRunning && admitsLiveCorrections && correctionPhase == .idle && authority?.isActive == true
        let drawing = admitsInFlightStrokeRevision
        guard localVoicePause.observe(level, samples: samples, seq: seq, running: running,
                                     deferring: drawing, now: now) else { return }
        if drawing, let plan = authority?.strokePlan {
            // Keep the microphone threshold and accumulated samples intact.
            // Silence or a command-bound revision disarms this pending pause.
            plan.onFinish = { [weak self, weak conn, weak plan] in
                let end = ContinuousClock.now
                guard let self, let conn, let plan, self.connection === conn,
                      self.authority?.strokePlan === plan, self.authority?.isActive == true,
                      self.isRunning, self.admitsLiveCorrections, self.correctionPhase == .idle,
                      self.liveAudioIsCurrent(at: end), self.localVoicePause.trigger(at: end) else { return }
                self.pauseForVoice(on: conn, at: end, requestPause: requestPause)
            }
            return
        }
        pauseForVoice(on: conn, at: now, requestPause: requestPause)
    }

    private func pauseForVoice(on conn: BrainConnection, at now: ContinuousClock.Instant,
                               requestPause: @escaping @MainActor (BrainConnection) async throws -> Void) {
        beginLiveCorrection(on: conn, at: now)
        // Never wait for transport before fencing writes. Even a failed send
        // leaves the local deadline armed and cannot restore authority.
        Task { [weak self] in
            guard self?.connection === conn, self?.correctionPhase == .draining else { return }
            try? await requestPause(conn)
        }
    }
}
