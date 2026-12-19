"""Adaptive Voice Activity Detection (VAD) & barge-in framing for 24kHz / 16kHz mono PCM16 streams.

Tracks a clamped exponential moving average noise floor, combines RMS energy, SNR, and
zero-crossing-rate (ZCR) heuristics, rejects DC rumble and high-ZCR impulse clicks, and
supports unvoiced fricative/aspirate continuation for English, Hindi, and mixed speech
without requiring live microphone hardware.
"""

from __future__ import annotations

import math
import struct
from collections import deque
from dataclasses import dataclass


@dataclass(slots=True)
class VADConfig:
    sample_rate: int = 24_000
    frame_ms: int = 20
    min_rms: float = 0.012
    noise_multiplier: float = 2.6
    min_zcr_voice: float = 0.002
    max_zcr_voice: float = 0.45
    max_zcr_unvoiced_continuation: float = 0.62
    attack_frames: int = 2
    barge_in_attack_frames: int = 2
    barge_in_rms_boost: float = 1.25
    hangover_frames: int = 15  # ~300 ms at 20 ms/frame
    noise_alpha: float = 0.05
    energy_floor_max: float = 0.06
    preroll_frames: int = 6
    cooldown_frames: int = 0

    @property
    def frame_samples(self) -> int:
        return max(1, (self.sample_rate * self.frame_ms) // 1000)

    @property
    def frame_bytes(self) -> int:
        return self.frame_samples * 2

    @classmethod
    def for_profile(cls, profile: str = "default", *, sample_rate: int = 24_000) -> VADConfig:
        """Return deterministic VAD presets tuned for speech characteristics."""
        key = profile.strip().lower()
        if key == "default":
            return cls(sample_rate=sample_rate)
        if key == "multilingual":
            # Longer hangover bridges Hindi/mixed aspirate and retroflex mid-word pauses;
            # wider continuation ZCR preserves sibilants/fricatives (स, श, फ, s, sh, f).
            return cls(
                sample_rate=sample_rate,
                attack_frames=2,
                barge_in_attack_frames=2,
                hangover_frames=20,  # ~400 ms
                max_zcr_voice=0.48,
                max_zcr_unvoiced_continuation=0.66,
                preroll_frames=8,
            )
        if key == "barge_in":
            # Low-latency interruption profile for English/Hindi/mixed speech during active output.
            return cls(
                sample_rate=sample_rate,
                attack_frames=2,
                barge_in_attack_frames=2,
                barge_in_rms_boost=1.35,
                hangover_frames=18,
                max_zcr_voice=0.46,
                max_zcr_unvoiced_continuation=0.64,
                preroll_frames=8,
            )
        if key == "noisy":
            return cls(
                sample_rate=sample_rate,
                min_rms=0.02,
                noise_multiplier=3.0,
                attack_frames=3,
                barge_in_attack_frames=2,
                barge_in_rms_boost=1.45,
                hangover_frames=20,
                energy_floor_max=0.08,
                preroll_frames=8,
            )
        raise ValueError(f"Unknown VAD profile: {profile!r}")


@dataclass(slots=True, frozen=True)
class VADFrameResult:
    is_speech: bool
    speech_started: bool
    speech_ended: bool
    rms: float
    zcr: float
    noise_floor: float
    frame_index: int
    barge_in: bool = False
    is_voiced: bool = False
    snr_db: float = 0.0
    speech_duration_ms: float = 0.0
    onset_timestamp_ms: float | None = None
    offset_timestamp_ms: float | None = None
    reason: str = "silence"


@dataclass(slots=True, frozen=True)
class BargeInEvent:
    """Deterministic interruption trigger emitted on speech onset while the agent is active."""

    frame_index: int
    timestamp_ms: float
    rms: float
    zcr: float
    snr_db: float
    noise_floor: float
    reason: str = "barge_in"


@dataclass(slots=True, frozen=True)
class SpeechSegment:
    """Framed speech utterance bounded by deterministic onset and offset frames."""

    start_frame: int
    end_frame: int
    onset_ms: float
    offset_ms: float
    duration_ms: float
    triggered_barge_in: bool
    pcm16: bytes


def compute_frame_metrics(pcm16: bytes) -> tuple[float, float, float, float]:
    """Compute `(rms, zcr, peak, dc_offset)` from little-endian mono PCM16 bytes."""
    n_samples = len(pcm16) // 2
    if n_samples == 0:
        return 0.0, 0.0, 0.0, 0.0
    samples = struct.unpack(f"<{n_samples}h", pcm16[: n_samples * 2])
    sq_sum = 0.0
    peak = 0.0
    sample_sum = 0.0
    crossings = 0
    prev = samples[0]
    for s in samples:
        norm = s / 32768.0
        sq_sum += norm * norm
        sample_sum += norm
        abs_norm = abs(norm)
        if abs_norm > peak:
            peak = abs_norm
        if (s >= 0 > prev) or (s < 0 <= prev):
            crossings += 1
        prev = s
    rms = math.sqrt(sq_sum / n_samples)
    zcr = crossings / max(1, n_samples - 1)
    dc_offset = sample_sum / n_samples
    return rms, zcr, peak, dc_offset


def compute_rms_and_zcr(pcm16: bytes) -> tuple[float, float]:
    """Compute normalized RMS amplitude (0..1) and zero-crossing rate (0..1) from little-endian PCM16."""
    rms, zcr, _peak, _dc = compute_frame_metrics(pcm16)
    return rms, zcr


class AdaptiveVAD:
    """Stateful streaming Voice Activity Detector with adaptive noise floor and barge-in framing."""

    def __init__(self, config: VADConfig | None = None) -> None:
        self.config = config or VADConfig()
        self.noise_floor: float = self.config.min_rms * 0.5
        self.in_speech: bool = False
        self._attack_count: int = 0
        self._silence_count: int = 0
        self._cooldown_remaining: int = 0
        self._frame_index: int = 0
        self._onset_frame: int | None = None
        self._utterance_triggered_barge_in: bool = False
        self._preroll: deque[bytes] = deque(maxlen=max(0, self.config.preroll_frames))
        self.barge_in_count: int = 0
        self.utterance_count: int = 0

    def reset(self) -> None:
        self.noise_floor = self.config.min_rms * 0.5
        self.in_speech = False
        self._attack_count = 0
        self._silence_count = 0
        self._cooldown_remaining = 0
        self._frame_index = 0
        self._onset_frame = None
        self._utterance_triggered_barge_in = False
        self._preroll.clear()
        self.barge_in_count = 0
        self.utterance_count = 0

    def drain_preroll(self) -> bytes:
        """Consume buffered pre-roll PCM16 frames preceding speech onset."""
        if not self._preroll:
            return b""
        data = b"".join(self._preroll)
        self._preroll.clear()
        return data

    def _compute_snr_db(self, rms: float) -> float:
        floor = max(1e-6, self.noise_floor)
        if rms <= 1e-6:
            return -60.0
        return round(max(-60.0, min(60.0, 20.0 * math.log10(rms / floor))), 2)

    def _timestamp_ms(self, frame_index: int) -> float:
        return round(frame_index * float(self.config.frame_ms), 2)

    def _update_noise_floor(self, rms: float) -> None:
        updated = (1.0 - self.config.noise_alpha) * self.noise_floor + self.config.noise_alpha * rms
        min_floor = self.config.min_rms * 0.25
        self.noise_floor = max(min_floor, min(self.config.energy_floor_max, updated))

    def process_frame(self, pcm16: bytes, *, agent_active: bool = False) -> VADFrameResult:
        self._frame_index += 1
        rms, zcr = compute_rms_and_zcr(pcm16)
        snr_db = self._compute_snr_db(rms)
        base_threshold = max(self.config.min_rms, self.noise_floor * self.config.noise_multiplier)
        threshold = base_threshold * (self.config.barge_in_rms_boost if (agent_active and not self.in_speech) else 1.0)

        speech_started = False
        speech_ended = False
        barge_in = False
        is_voiced = False
        onset_ts: float | None = None
        offset_ts: float | None = None
        duration_ms = 0.0
        reason = "silence"

        if self._cooldown_remaining > 0 and not self.in_speech:
            self._cooldown_remaining -= 1
            self._update_noise_floor(rms)
            return VADFrameResult(
                is_speech=False,
                speech_started=False,
                speech_ended=False,
                rms=round(rms, 5),
                zcr=round(zcr, 4),
                noise_floor=round(self.noise_floor, 5),
                frame_index=self._frame_index,
                snr_db=snr_db,
                reason="cooldown",
            )

        if not self.in_speech:
            if rms < threshold:
                self._attack_count = 0
                self._update_noise_floor(rms)
                self._preroll.append(pcm16)
                reason = "silence"
            elif zcr < self.config.min_zcr_voice:
                self._attack_count = 0
                self._preroll.append(pcm16)
                reason = "dc_rejected"
            elif zcr > self.config.max_zcr_voice:
                self._attack_count = 0
                self._preroll.append(pcm16)
                reason = "high_zcr_rejected"
            else:
                is_voiced = True
                self._attack_count += 1
                required_attack = (
                    max(1, self.config.barge_in_attack_frames)
                    if agent_active
                    else max(1, self.config.attack_frames)
                )
                if self._attack_count >= required_attack:
                    self.in_speech = True
                    self._silence_count = 0
                    self._onset_frame = max(1, self._frame_index - self._attack_count + 1)
                    onset_ts = self._timestamp_ms(self._onset_frame - 1)
                    speech_started = True
                    self.utterance_count += 1
                    if agent_active:
                        barge_in = True
                        self._utterance_triggered_barge_in = True
                        self.barge_in_count += 1
                        reason = "barge_in"
                    else:
                        self._utterance_triggered_barge_in = False
                        reason = "speech_onset"
                else:
                    self._preroll.append(pcm16)
                    reason = "attack"
        else:
            # Allow slightly higher ZCR during active speech to preserve English/Hindi
            # sibilants, fricatives, and aspirates (e.g. स, श, फ, ख, s, sh, f, th).
            continuation_voice = (
                rms >= base_threshold
                and self.config.min_zcr_voice <= zcr <= self.config.max_zcr_unvoiced_continuation
            )
            if continuation_voice:
                is_voiced = True
                self._silence_count = 0
                reason = "speech"
            else:
                self._silence_count += 1
                if self._silence_count >= self.config.hangover_frames:
                    self.in_speech = False
                    offset_ts = self._timestamp_ms(self._frame_index)
                    if self._onset_frame is not None:
                        onset_ts = self._timestamp_ms(self._onset_frame - 1)
                        duration_ms = round((self._frame_index - self._onset_frame + 1) * float(self.config.frame_ms), 2)
                    self._onset_frame = None
                    self._attack_count = 0
                    self._silence_count = 0
                    self._cooldown_remaining = max(0, self.config.cooldown_frames)
                    self._utterance_triggered_barge_in = False
                    speech_ended = True
                    reason = "speech_offset"
                else:
                    reason = "hangover"

        if self.in_speech and self._onset_frame is not None:
            onset_ts = self._timestamp_ms(self._onset_frame - 1)
            duration_ms = round((self._frame_index - self._onset_frame + 1) * float(self.config.frame_ms), 2)

        return VADFrameResult(
            is_speech=self.in_speech,
            speech_started=speech_started,
            speech_ended=speech_ended,
            rms=round(rms, 5),
            zcr=round(zcr, 4),
            noise_floor=round(self.noise_floor, 5),
            frame_index=self._frame_index,
            barge_in=barge_in,
            is_voiced=is_voiced,
            snr_db=snr_db,
            speech_duration_ms=duration_ms,
            onset_timestamp_ms=onset_ts,
            offset_timestamp_ms=offset_ts,
            reason=reason,
        )

    def flush(self) -> VADFrameResult | None:
        """Close an in-progress speech segment cleanly on Stop or end-of-stream."""
        self._preroll.clear()
        self._attack_count = 0
        self._silence_count = 0
        if not self.in_speech:
            return None
        onset_ts = self._timestamp_ms(self._onset_frame - 1) if self._onset_frame is not None else None
        offset_ts = self._timestamp_ms(self._frame_index)
        duration_ms = (
            round((self._frame_index - self._onset_frame + 1) * float(self.config.frame_ms), 2)
            if self._onset_frame is not None
            else 0.0
        )
        self.in_speech = False
        self._onset_frame = None
        self._utterance_triggered_barge_in = False
        return VADFrameResult(
            is_speech=False,
            speech_started=False,
            speech_ended=True,
            rms=0.0,
            zcr=0.0,
            noise_floor=round(self.noise_floor, 5),
            frame_index=self._frame_index,
            speech_duration_ms=duration_ms,
            onset_timestamp_ms=onset_ts,
            offset_timestamp_ms=offset_ts,
            reason="flushed",
        )

    def process_stream(self, pcm_stream: bytes, *, agent_active: bool = False) -> list[VADFrameResult]:
        """Deterministically split raw PCM16 bytes into fixed-width frames and run VAD."""
        step = self.config.frame_bytes
        usable = (len(pcm_stream) // step) * step
        results: list[VADFrameResult] = []
        for pos in range(0, usable, step):
            results.append(self.process_frame(pcm_stream[pos : pos + step], agent_active=agent_active))
        return results

    def segment_stream(self, pcm_stream: bytes, *, agent_active: bool = False) -> tuple[list[SpeechSegment], list[BargeInEvent]]:
        """Extract complete SpeechSegments and BargeInEvents deterministically from raw PCM16 bytes."""
        step = self.config.frame_bytes
        usable = (len(pcm_stream) // step) * step
        segments: list[SpeechSegment] = []
        barge_ins: list[BargeInEvent] = []
        current_pcm = bytearray()
        start_frame = 0
        onset_ms = 0.0
        saw_barge_in = False

        effective_attack = max(
            1,
            self.config.barge_in_attack_frames if agent_active else self.config.attack_frames,
        )
        for pos in range(0, usable, step):
            frame = pcm_stream[pos : pos + step]
            res = self.process_frame(frame, agent_active=agent_active)
            if res.speech_started:
                current_pcm.clear()
                current_pcm.extend(self.drain_preroll())
                start_frame = max(1, res.frame_index - effective_attack + 1)
                onset_ms = res.onset_timestamp_ms if res.onset_timestamp_ms is not None else self._timestamp_ms(start_frame - 1)
                saw_barge_in = res.barge_in
                if res.barge_in:
                    barge_ins.append(
                        BargeInEvent(
                            frame_index=res.frame_index,
                            timestamp_ms=onset_ms,
                            rms=res.rms,
                            zcr=res.zcr,
                            snr_db=res.snr_db,
                            noise_floor=res.noise_floor,
                            reason=res.reason,
                        )
                    )
            if res.is_speech:
                current_pcm.extend(frame)
            elif res.speech_ended and current_pcm:
                offset_ms = res.offset_timestamp_ms if res.offset_timestamp_ms is not None else self._timestamp_ms(res.frame_index)
                segments.append(
                    SpeechSegment(
                        start_frame=start_frame,
                        end_frame=res.frame_index,
                        onset_ms=onset_ms,
                        offset_ms=offset_ms,
                        duration_ms=res.speech_duration_ms,
                        triggered_barge_in=saw_barge_in,
                        pcm16=bytes(current_pcm),
                    )
                )
                current_pcm.clear()
                saw_barge_in = False

        flushed = self.flush()
        if flushed is not None and current_pcm:
            offset_ms = flushed.offset_timestamp_ms if flushed.offset_timestamp_ms is not None else self._timestamp_ms(flushed.frame_index)
            segments.append(
                SpeechSegment(
                    start_frame=start_frame,
                    end_frame=flushed.frame_index,
                    onset_ms=onset_ms,
                    offset_ms=offset_ms,
                    duration_ms=flushed.speech_duration_ms,
                    triggered_barge_in=saw_barge_in,
                    pcm16=bytes(current_pcm),
                )
            )
        return segments, barge_ins
