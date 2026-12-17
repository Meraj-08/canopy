"""Adaptive Voice Activity Detection (VAD) for 24kHz / 16kHz mono PCM16 streams.

Tracks a rolling ambient noise floor via exponential moving average, combines RMS energy
and zero-crossing-rate (ZCR) heuristics, and applies attack/hangover hysteresis so brief
keystrokes or clicks do not false-trigger speech and mid-word dips do not prematurely end it.
"""

from __future__ import annotations

import math
import struct
from dataclasses import dataclass


@dataclass(slots=True)
class VADConfig:
    sample_rate: int = 24_000
    frame_ms: int = 20
    min_rms: float = 0.012
    noise_multiplier: float = 2.6
    max_zcr_voice: float = 0.45
    attack_frames: int = 2
    hangover_frames: int = 15  # ~300ms at 20ms/frame
    noise_alpha: float = 0.05


@dataclass(slots=True, frozen=True)
class VADFrameResult:
    is_speech: bool
    speech_started: bool
    speech_ended: bool
    rms: float
    zcr: float
    noise_floor: float
    frame_index: int


def compute_rms_and_zcr(pcm16: bytes) -> tuple[float, float]:
    """Compute normalized RMS amplitude (0..1) and zero-crossing rate (0..1) from little-endian PCM16."""
    n_samples = len(pcm16) // 2
    if n_samples == 0:
        return 0.0, 0.0
    samples = struct.unpack(f"<{n_samples}h", pcm16[: n_samples * 2])
    sq_sum = 0.0
    crossings = 0
    prev = samples[0]
    for s in samples:
        norm = s / 32768.0
        sq_sum += norm * norm
        if (s >= 0 > prev) or (s < 0 <= prev):
            crossings += 1
        prev = s
    rms = math.sqrt(sq_sum / n_samples)
    zcr = crossings / max(1, n_samples - 1)
    return rms, zcr


class AdaptiveVAD:
    """Stateful streaming Voice Activity Detector with adaptive noise floor."""

    def __init__(self, config: VADConfig | None = None) -> None:
        self.config = config or VADConfig()
        self.noise_floor: float = self.config.min_rms * 0.5
        self.in_speech: bool = False
        self._attack_count: int = 0
        self._silence_count: int = 0
        self._frame_index: int = 0

    def reset(self) -> None:
        self.noise_floor = self.config.min_rms * 0.5
        self.in_speech = False
        self._attack_count = 0
        self._silence_count = 0
        self._frame_index = 0

    def process_frame(self, pcm16: bytes) -> VADFrameResult:
        self._frame_index += 1
        rms, zcr = compute_rms_and_zcr(pcm16)
        threshold = max(self.config.min_rms, self.noise_floor * self.config.noise_multiplier)
        raw_voice = (rms >= threshold) and (zcr <= self.config.max_zcr_voice)

        speech_started = False
        speech_ended = False

        if not self.in_speech:
            if raw_voice:
                self._attack_count += 1
                if self._attack_count >= self.config.attack_frames:
                    self.in_speech = True
                    self._silence_count = 0
                    speech_started = True
            else:
                self._attack_count = 0
                # Adapt ambient noise floor slowly during non-speech
                self.noise_floor = (
                    (1.0 - self.config.noise_alpha) * self.noise_floor
                    + self.config.noise_alpha * rms
                )
        else:
            if raw_voice:
                self._silence_count = 0
            else:
                self._silence_count += 1
                if self._silence_count >= self.config.hangover_frames:
                    self.in_speech = False
                    self._attack_count = 0
                    self._silence_count = 0
                    speech_ended = True

        return VADFrameResult(
            is_speech=self.in_speech,
            speech_started=speech_started,
            speech_ended=speech_ended,
            rms=round(rms, 5),
            zcr=round(zcr, 4),
            noise_floor=round(self.noise_floor, 5),
            frame_index=self._frame_index,
        )
