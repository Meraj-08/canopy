"""Tests for Canopy Brain streaming audio pipeline (AdaptiveVAD, UtteranceTracker, STT)."""

from __future__ import annotations

import math
import struct
import sys
import unittest
import wave
import io
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.audio import (
    AdaptiveVAD,
    EndpointState,
    FakeStreamingSTT,
    UtteranceTracker,
    VADConfig,
    compute_rms_and_zcr,
    pcm16_to_wav_bytes,
)


def _make_sine_pcm16(freq_hz: float, amplitude: float, n_samples: int = 480, sr: int = 24_000) -> bytes:
    samples = [
        int(max(-32767, min(32767, amplitude * 32767.0 * math.sin(2.0 * math.pi * freq_hz * i / sr))))
        for i in range(n_samples)
    ]
    return struct.pack(f"<{n_samples}h", *samples)


def _make_silence_pcm16(n_samples: int = 480) -> bytes:
    return b"\x00\x00" * n_samples


def _make_high_zcr_click(n_samples: int = 480) -> bytes:
    # Alternating +amp / -amp produces ZCR ~ 1.0 (non-voice impulse noise)
    samples = [12000 if i % 2 == 0 else -12000 for i in range(n_samples)]
    return struct.pack(f"<{n_samples}h", *samples)


class TestAdaptiveVAD(unittest.TestCase):
    def test_rms_and_zcr_metrics(self) -> None:
        rms_s, zcr_s = compute_rms_and_zcr(_make_silence_pcm16())
        self.assertEqual(rms_s, 0.0)
        self.assertEqual(zcr_s, 0.0)

        rms_v, zcr_v = compute_rms_and_zcr(_make_sine_pcm16(300.0, 0.4))
        self.assertGreater(rms_v, 0.25)
        self.assertLess(zcr_v, 0.1)

    def test_speech_start_hangover_end_and_click_rejection(self) -> None:
        vad = AdaptiveVAD(VADConfig(attack_frames=2, hangover_frames=3))
        # High-ZCR keyboard click must NOT trigger speech
        for _ in range(5):
            r = vad.process_frame(_make_high_zcr_click())
            self.assertFalse(r.is_speech)

        voice = _make_sine_pcm16(260.0, 0.35)
        r1 = vad.process_frame(voice)
        self.assertFalse(r1.is_speech)
        r2 = vad.process_frame(voice)
        self.assertTrue(r2.is_speech)
        self.assertTrue(r2.speech_started)

        # Brief 2-frame dip stays in speech due to hangover_frames=3
        self.assertTrue(vad.process_frame(_make_silence_pcm16()).is_speech)
        self.assertTrue(vad.process_frame(_make_silence_pcm16()).is_speech)
        r_end = vad.process_frame(_make_silence_pcm16())
        self.assertFalse(r_end.is_speech)
        self.assertTrue(r_end.speech_ended)


class TestUtteranceTracker(unittest.TestCase):
    def test_trailing_conjunctions_en_and_hi(self) -> None:
        tr = UtteranceTracker(short_silence_ms=300.0, incomplete_silence_ms=900.0)
        d1 = tr.on_partial("Open Safari and", now=10.0)
        self.assertEqual(d1.state, EndpointState.INCOMPLETE)
        self.assertEqual(d1.reason, "trailing_conjunction")

        d2 = tr.on_partial("सफारी खोलो और", now=10.4)
        self.assertEqual(d2.state, EndpointState.INCOMPLETE)

        # Complete phrase with terminal punctuation triggers speculative ready immediately
        d3 = tr.on_partial("Open Calculator.", now=11.0)
        self.assertEqual(d3.state, EndpointState.SPECULATIVE_READY)

        # Matching final transcript reuses speculative plan
        df = tr.on_final("Open Calculator")
        self.assertEqual(df.state, EndpointState.FINAL_READY)
        self.assertTrue(df.reused_speculative)

    def test_final_correction_when_transcript_changes(self) -> None:
        tr = UtteranceTracker(short_silence_ms=300.0)
        tr.on_partial("Open Notes.", now=1.0)
        df = tr.on_final("Open Notion")
        self.assertEqual(df.state, EndpointState.CORRECTION_NEEDED)
        self.assertFalse(df.reused_speculative)


class TestSTTAdapters(unittest.IsolatedAsyncioTestCase):
    async def test_wav_packaging_and_30s_privacy_cap(self) -> None:
        # 35 seconds of 24kHz mono PCM16 must be capped at 30 seconds
        oversized = b"\x01\x00" * (24_000 * 35)
        wav_data = pcm16_to_wav_bytes(oversized, sample_rate=24_000)
        with wave.open(io.BytesIO(wav_data), "rb") as wf:
            self.assertEqual(wf.getnchannels(), 1)
            self.assertEqual(wf.getframerate(), 24_000)
            self.assertEqual(wf.getnframes(), 24_000 * 30)

        stt = FakeStreamingSTT(canned_text="कैलकुलेटर खोलो", language="hi")
        res = await stt.transcribe(_make_sine_pcm16(250.0, 0.2))
        self.assertEqual(res.text, "कैलकुलेटर खोलो")
        self.assertEqual(res.language, "hi")


if __name__ == "__main__":
    unittest.main()
