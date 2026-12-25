"""Deterministic offline tests for Whisper incremental partial-text streaming."""

from __future__ import annotations

import asyncio
import json
import math
import os
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.audio.stt import LocalWhisperSTT, STTResult, stabilize_partial_text
from canopy_brain.audio.stream import VoiceInput
from canopy_brain.live import LiveSession, LiveState

# 20 ms frames at 24 kHz mono PCM16 (480 samples = 960 bytes)
NOTE = struct.pack("<480h", *(int(14000 * math.sin(i * math.pi / 40)) for i in range(480)))
QUIET = bytes(960)


class _ScriptedPartialSTT:
    """Offline STT double supporting transcribe_partial and final transcribe."""

    def __init__(self, partials: list[STTResult | Exception | None], final: STTResult) -> None:
        self._partials = list(partials)
        self._final = final
        self.partial_calls = 0
        self.final_calls = 0

    async def transcribe_partial(
        self, pcm16: bytes, *, sample_rate: int = 24_000, language_hint: str = "auto"
    ) -> STTResult | None:
        self.partial_calls += 1
        if not self._partials:
            return None
        item = self._partials.pop(0)
        if isinstance(item, Exception):
            raise item
        return item

    async def transcribe(
        self, pcm16: bytes, *, sample_rate: int = 24_000, language_hint: str = "auto"
    ) -> STTResult:
        self.final_calls += 1
        return self._final


class TestStabilizePartialText(unittest.TestCase):
    def test_monotonic_growth_and_truncation_suppression(self) -> None:
        self.assertEqual(stabilize_partial_text("", "Open"), "Open")
        self.assertEqual(stabilize_partial_text("Open", "Open Safari"), "Open Safari")
        # Shorter prefix from a noisy window must not jump the preview backward.
        self.assertEqual(stabilize_partial_text("Open Safari", "Open"), "Open Safari")
        self.assertEqual(stabilize_partial_text("Open Safari", "Open Safari"), "Open Safari")

    def test_rejects_invalid_and_control_characters(self) -> None:
        self.assertEqual(stabilize_partial_text("Open", "bad\ufffdtext"), "Open")
        self.assertEqual(stabilize_partial_text("Open", "bad\x00text"), "Open")
        self.assertEqual(stabilize_partial_text("Open", "   "), "Open")

    def test_preserves_devanagari_and_allows_hindi_hinglish_corrections(self) -> None:
        # Real correction from Romanized Hinglish to Devanagari Hindi.
        self.assertEqual(stabilize_partial_text("Kal meeting", "कल मीटिंग"), "कल मीटिंग")
        # Truncation of Devanagari preview is suppressed.
        self.assertEqual(stabilize_partial_text("कैनोपी नोट्स", "कैनोपी"), "कैनोपी नोट्स")
        # Vowel signs are preserved after NFC normalization (खोलो != खेलो).
        self.assertEqual(stabilize_partial_text("खोलो", "खेलो"), "खेलो")


class TestVoiceInputWhisperPartials(unittest.IsolatedAsyncioTestCase):
    async def _make_voice(self, stt, *, language: str = "auto"):
        live = LiveSession()
        commands: list[str] = []
        errors: list[str] = []
        partials: list[str] = []
        clears: list[bool] = []
        stops: list[str] = []

        async def on_command(text: str) -> None:
            commands.append(text)

        async def on_error(text: str) -> None:
            errors.append(text)

        async def on_partial(text: str) -> None:
            partials.append(text)

        async def on_partial_clear() -> None:
            clears.append(True)

        async def on_stop(text: str) -> None:
            stops.append(text)

        voice = VoiceInput(
            live,
            stt=stt,
            on_command=on_command,
            on_error=on_error,
            on_partial=on_partial,
            on_partial_clear=on_partial_clear,
            on_stop=on_stop,
            on_interrupt=AsyncMock(),
            partial_min_ms=60.0,   # 3 frames
            partial_interval_ms=80.0,  # 4 frames
        )
        self.addAsyncCleanup(voice.stop)
        live.start()
        self.assertTrue(voice.start(language))
        return live, voice, commands, errors, partials, clears, stops

    async def test_emits_monotonic_partials_and_clears_on_final_without_dispatching(self) -> None:
        stt = _ScriptedPartialSTT(
            partials=[
                STTResult("Canopy open", "en", 1.0, "whisper.cpp", partial=True, confidence=0.9),
                STTResult("Canopy", "en", 1.0, "whisper.cpp", partial=True, confidence=0.9),  # suppressed
                STTResult("Canopy open Calculator", "en", 1.0, "whisper.cpp", partial=True, confidence=0.9),
            ],
            final=STTResult("Canopy, open Calculator", "en", 1.0, "whisper.cpp", partial=False, confidence=0.95),
        )
        _live, voice, commands, errors, partials, clears, stops = await self._make_voice(stt, language="en")

        seq = 1
        # Feed 4 frames at a time so each partial window finishes deterministically.
        for _ in range(4):
            voice.feed(seq, NOTE * 4)
            seq += 1
            await asyncio.sleep(0.01)

        # No command or stop should have fired during speech.
        self.assertEqual(commands, [])
        self.assertEqual(stops, [])
        self.assertEqual(errors, [])
        self.assertEqual(partials, ["Canopy open", "Canopy open Calculator"])

        # Now end the utterance with silence.
        voice.feed(seq, QUIET * 26)
        await asyncio.sleep(0.02)
        self.assertEqual(commands, ["open Calculator"])
        self.assertGreaterEqual(len(clears), 1)

    async def test_hindi_and_hinglish_corrections_update_preview(self) -> None:
        stt = _ScriptedPartialSTT(
            partials=[
                STTResult("canopy notes", "auto", 1.0, "whisper.cpp", partial=True, confidence=0.8),
                STTResult("कैनोपी नोट्स खोलो", "hi", 1.0, "whisper.cpp", partial=True, confidence=0.9),
            ],
            final=STTResult("कैनोपी, नोट्स खोलो", "hi", 1.0, "whisper.cpp", partial=False, confidence=0.95),
        )
        _live, voice, commands, _errors, partials, clears, stops = await self._make_voice(stt, language="auto")

        for seq in range(1, 4):
            voice.feed(seq, NOTE * 4)
            await asyncio.sleep(0.01)

        self.assertEqual(partials, ["canopy notes", "कैनोपी नोट्स खोलो"])
        self.assertEqual(commands, [])
        self.assertEqual(stops, [])

        voice.feed(4, QUIET * 26)
        await asyncio.sleep(0.02)
        self.assertEqual(commands, ["नोट्स खोलो"])
        self.assertGreaterEqual(len(clears), 1)

    async def test_mid_utterance_early_stop_english_hindi_hinglish(self) -> None:
        for language, phrase in [("en", "Stop"), ("hi", "रुको"), ("auto", "ruko")]:
            with self.subTest(language=language, phrase=phrase):
                stt = _ScriptedPartialSTT(
                    partials=[
                        STTResult(phrase, language, 1.0, "whisper.cpp", partial=True, confidence=0.9),
                    ],
                    final=STTResult("Open Calculator", language, 1.0, "whisper.cpp", partial=False, confidence=0.95),
                )
                _live, voice, commands, _errors, _partials, _clears, stops = await self._make_voice(
                    stt, language=language
                )
                voice.feed(1, NOTE * 6)
                await asyncio.sleep(0.02)
                self.assertEqual(len(stops), 1)
                self.assertEqual(commands, [])
                self.assertEqual(stt.final_calls, 0)

    async def test_partial_failure_falls_back_cleanly_to_final_output(self) -> None:
        stt = _ScriptedPartialSTT(
            partials=[
                RuntimeError("whisper-cli partial unsupported"),
                None,
            ],
            final=STTResult("Canopy, open Safari", "en", 1.0, "whisper.cpp", partial=False, confidence=0.95),
        )
        _live, voice, commands, errors, partials, _clears, stops = await self._make_voice(stt, language="en")

        voice.feed(1, NOTE * 4)
        await asyncio.sleep(0.01)
        voice.feed(2, NOTE * 4)
        await asyncio.sleep(0.01)
        voice.feed(3, QUIET * 26)
        await asyncio.sleep(0.02)

        self.assertEqual(partials, [])
        self.assertEqual(errors, [])
        self.assertEqual(stops, [])
        self.assertEqual(commands, ["open Safari"])


@unittest.skipUnless(os.name == "posix", "Uses a shebang-based mock CLI")
class TestLocalWhisperSTTPartialFallback(unittest.IsolatedAsyncioTestCase):
    async def test_transcribe_partial_returns_partial_result_and_deletes_temp_clip(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            model = Path(td, "model")
            model.touch()
            binary = Path(td, "whisper-cli")
            binary.write_text(f"""#!{sys.executable}
import json, sys
from pathlib import Path
wav_path = sys.argv[sys.argv.index("-f") + 1]
Path(sys.argv[sys.argv.index("-m") + 1]).write_text(wav_path)
out = Path(sys.argv[sys.argv.index("--output-file") + 1]).with_suffix(".json")
out.write_text(json.dumps({{"transcription": [{{
    "text": " कैनोपी, नोट्स खोलो",
    "tokens": [{{"text": " कैनोपी, नोट्स खोलो", "p": 0.91}}],
}}]}}))
""")
            binary.chmod(0o700)
            stt = LocalWhisperSTT(binary, model)
            result = await stt.transcribe_partial(NOTE * 6, sample_rate=24_000, language_hint="hi")
            self.assertIsNotNone(result)
            assert result is not None
            self.assertTrue(result.partial)
            self.assertEqual(result.text, "कैनोपी, नोट्स खोलो")
            self.assertEqual(result.backend, "whisper.cpp")
            self.assertFalse(Path(model.read_text()).exists())

    async def test_final_only_cli_falls_back_cleanly_on_partial(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            model = Path(td, "model")
            model.touch()
            binary = Path(td, "whisper-cli")
            # Simulates a legacy binary that only prints stdout and fails to write JSON.
            binary.write_text(f"#!{sys.executable}\nprint('Open Calculator')\n")
            binary.chmod(0o700)
            stt = LocalWhisperSTT(binary, model)
            self.assertIsNone(await stt.transcribe_partial(NOTE * 6, sample_rate=24_000, language_hint="en"))


if __name__ == "__main__":
    unittest.main()
