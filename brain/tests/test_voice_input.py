"""Exercise the binary audio path without accessing the mic or any STT service."""

import asyncio
import math
import os
import struct
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.audio import FakeStreamingSTT, OpenAIWhisperSTT, STTResult
from canopy_brain.audio.stream import VoiceInput, configured_stt
from canopy_brain.live import LiveSession, LiveState

NOTE = struct.pack("<480h", *(int(14000 * math.sin(i * math.pi / 40)) for i in range(480)))
QUIET = bytes(960)
SENTENCE = NOTE * 10 + QUIET * 26


class TestVoiceConfig(unittest.TestCase):
    def test_stt_is_local_by_default_and_cannot_be_enabled_with_just_a_key(self):
        with patch.dict(os.environ, {"OPENAI_API_KEY": "test"}, clear=True):
            self.assertIsNone(configured_stt())
            os.environ["CANOPY_STT"] = "openai"
            self.assertIsInstance(configured_stt(), OpenAIWhisperSTT)
            del os.environ["OPENAI_API_KEY"]
            self.assertIsNone(configured_stt())

class TestVoiceInput(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.live = LiveSession()
        self.commands = asyncio.Queue()
        self.errors = asyncio.Queue()
        self.interrupt = AsyncMock()
        self.stt = FakeStreamingSTT("कैनोपी, नीचे स्क्रॉल करो", "hi")
        self.voice = VoiceInput(self.live, stt=self.stt, on_command=self.commands.put,
                                on_error=self.errors.put, on_interrupt=self.interrupt)
        self.addAsyncCleanup(self.voice.stop)

    def start(self):
        self.live.start()
        self.assertTrue(self.voice.start("hi"))

    async def test_live_mode_required_and_silence_ignored(self):
        self.assertFalse(self.voice.start())
        self.voice.feed(1, SENTENCE)
        self.start()
        for seq in range(20):
            self.voice.feed(seq, QUIET * 40)
        await self.voice.stop()
        self.voice.feed(21, SENTENCE)
        self.assertTrue(self.commands.empty())
        self.interrupt.assert_not_called()

    async def test_stale_voice_events_cannot_restart_stopped_session(self):
        self.start()
        for sequence in range(500):
            self.live.accept_frame(sequence)
        self.assertLessEqual(len(self.live.events), 256)
        self.live.stop()
        self.live.on_user_barge_in()
        await self.live.on_partial_transcript("Open Calculator", is_final=True)
        self.voice.feed(1, SENTENCE)
        self.assertEqual(self.live.state, LiveState.STOPPED)
        self.assertTrue(all(e.kind == "state" for e in self.live.events))
        self.interrupt.assert_not_called()

    async def test_irregular_chunks_replay_rollover_and_interruption(self):
        self.start()
        self.live.state = LiveState.SPEAKING
        spy = AsyncMock(wraps=self.stt.transcribe)
        self.stt.transcribe = spy
        self.voice.feed(0xFFFFFFFF, SENTENCE[:2400])
        self.voice.feed(0xFFFFFFFF, SENTENCE[:2400])
        self.assertEqual(self.live.state, LiveState.LISTENING)
        await asyncio.sleep(0)
        self.interrupt.assert_awaited_once()
        self.assertTrue(self.commands.empty())
        self.voice.feed(0, SENTENCE[2400:])
        self.assertEqual(await asyncio.wait_for(self.commands.get(), 1), "नीचे स्क्रॉल करो")
        spy.assert_awaited_once_with(NOTE * 10 + QUIET * 24, sample_rate=24000, language_hint="hi")
        self.voice.feed(0, SENTENCE)
        self.voice.feed(0xFFFFFFFF, SENTENCE)
        await asyncio.sleep(0)
        self.assertTrue(self.commands.empty())

    async def test_repeated_supersession_discards_speech_tail_until_silence(self):
        self.start()
        self.stt.transcribe = AsyncMock(wraps=self.stt.transcribe)
        self.voice.feed(1, NOTE * 10)
        await asyncio.sleep(0)
        self.voice.supersede()  # ax.elements
        self.voice.supersede()  # input.text.append before the next packet
        self.voice.feed(2, SENTENCE)
        self.assertIsNone(self.voice._recognition)
        self.interrupt.assert_awaited_once()
        self.voice.feed(3, SENTENCE)
        self.assertEqual(await asyncio.wait_for(self.commands.get(), 1), "नीचे स्क्रॉल करो")
        self.stt.transcribe.assert_awaited_once()

    async def test_damaged_packet_drops_inflight_utterance_then_recovers(self):
        self.start()
        self.voice.feed(1, NOTE * 10)
        self.voice.feed(3, NOTE * 8 + QUIET * 28)
        self.voice.feed(4, b"x")
        self.voice.feed(5, SENTENCE)
        self.assertIsNone(self.voice._recognition)
        self.voice.feed(6, SENTENCE)
        self.assertEqual(await asyncio.wait_for(self.commands.get(), 1), "नीचे स्क्रॉल करो")

    async def test_new_speech_cancels_stale_recognition_even_when_adapter_returns(self):
        self.start()
        entered = asyncio.Event()

        async def delayed(*args, **kwargs):
            entered.set()
            try:
                await asyncio.Event().wait()
            except asyncio.CancelledError:
                return STTResult("Canopy, open Calculator", "en", 0, "fake", confidence=1)

        self.stt.transcribe = delayed
        self.voice.feed(1, SENTENCE)
        await asyncio.wait_for(entered.wait(), 1)
        self.voice.stt = FakeStreamingSTT("Canopy, Open Safari")
        self.voice.feed(2, SENTENCE)
        self.assertEqual(await asyncio.wait_for(self.commands.get(), 1), "Open Safari")
        self.assertTrue(self.commands.empty())

    async def test_stop_cancels_worker_and_discards_outstanding_audio(self):
        self.start()
        started, cancelled = asyncio.Event(), asyncio.Event()

        async def delayed(*args, **kwargs):
            started.set()
            try:
                await asyncio.Event().wait()
            finally:
                cancelled.set()

        self.stt.transcribe = delayed
        self.voice.feed(1, SENTENCE)
        await asyncio.wait_for(started.wait(), 1)
        self.voice.feed(2, NOTE)
        await self.voice.stop()
        self.assertTrue(cancelled.is_set())
        self.assertTrue(self.commands.empty())
        self.assertTrue(self.errors.empty())
        self.assertFalse(self.voice._preroll)

    async def test_partial_and_failed_transcriptions_are_never_commands(self):
        self.start()
        partial = STTResult("Open Safari", "en", 0, "fake", partial=True)
        self.stt.transcribe = AsyncMock(side_effect=[partial, RuntimeError("private words")])
        self.voice.feed(1, SENTENCE)
        await self.voice._recognition
        self.voice.feed(2, SENTENCE)
        self.assertNotIn("private words", await asyncio.wait_for(self.errors.get(), 1))
        self.assertTrue(self.commands.empty())

    async def test_failed_interruption_blocks_the_followup_command(self):
        self.start()
        self.interrupt.side_effect = RuntimeError("private details")
        self.voice.feed(1, SENTENCE)
        message = await asyncio.wait_for(self.errors.get(), 1)
        self.assertIn("cancellation failed", message)
        self.assertNotIn("private details", message)
        self.voice.feed(2, SENTENCE)
        await asyncio.sleep(0)
        self.interrupt.assert_awaited_once()
        self.assertTrue(self.commands.empty())

    async def test_explicit_remote_backend_uses_hindi_hint_and_unmodified_wire_samples(self):
        # Replace the entire HTTP client before starting the pipeline.
        with patch.dict(os.environ, {"CANOPY_STT": "openai", "OPENAI_API_KEY": "test"}, clear=True), \
                patch("canopy_brain.audio.stt.httpx.AsyncClient") as factory:
            post = factory.return_value.__aenter__.return_value.post
            post.return_value.raise_for_status = unittest.mock.Mock()
            post.return_value.json = unittest.mock.Mock(return_value={
                "text": "कैनोपी, नीचे स्क्रॉल करो", "logprobs": [{"logprob": -0.01}, {"logprob": -0.02}],
            })
            self.voice.stt = configured_stt()
            self.start()
            self.voice.feed(1, SENTENCE)
            self.assertEqual(await asyncio.wait_for(self.commands.get(), 1), "नीचे स्क्रॉल करो")
            post.assert_awaited_once()
            args = post.await_args.kwargs
            self.assertEqual(args["data"]["language"], "hi")
            self.assertEqual(args["data"]["include[]"], "logprobs")
            self.assertTrue(args["files"]["file"][1].endswith(NOTE * 10 + QUIET * 24))

    async def test_oversized_command_is_never_split_into_desktop_actions(self):
        self.start()
        with patch("canopy_brain.audio.stream._MAX_BYTES", len(NOTE) * 38):
            self.voice.feed(1, NOTE * 45)
            self.voice.feed(2, SENTENCE)
            self.assertIn("too long", await asyncio.wait_for(self.errors.get(), 1))
            self.assertIsNone(self.voice._recognition)
            self.voice.feed(3, QUIET * 30)
            self.voice.feed(4, NOTE * 45)
            self.voice.feed(5, QUIET * 30)
            self.assertTrue(self.commands.empty())

    @unittest.skipUnless(os.name == "posix", "Uses a shebang-based mock CLI")
    async def test_invalid_local_output_never_treats_stdout_as_a_spoken_stop(self):
        from canopy_brain.audio import LocalWhisperSTT

        with tempfile.TemporaryDirectory() as td:
            model = Path(td, "model")
            model.touch()
            binary = Path(td, "recognizer")
            binary.write_text(f"#!{sys.executable}\nprint('Stop')\n")
            binary.chmod(0o700)
            with self.assertRaisesRegex(RuntimeError, "Invalid local Whisper transcript"):
                await LocalWhisperSTT(binary, model).transcribe(SENTENCE, sample_rate=24000, language_hint="en")

    async def test_whisper_subprocess_receives_mono_16khz_and_deletes_temporary_clip(self):
        with tempfile.TemporaryDirectory() as td:
            model = Path(td, "model")
            model.touch()
            binary = Path(td, "recognizer")
            binary.write_text(f"""#!{sys.executable}
import json, os, sys, wave
from pathlib import Path
assert "CANOPY_OWNER_TOKEN" not in os.environ
p = sys.argv[sys.argv.index("-f") + 1]
assert sys.argv[sys.argv.index("-l") + 1] == "hi"
with wave.open(p) as w:
    assert (w.getnchannels(), w.getframerate(), w.getsampwidth()) == (1, 16000, 2)
    assert w.getnframes() == 34 * 320
Path(sys.argv[sys.argv.index("-m") + 1]).write_text(p)
out = Path(sys.argv[sys.argv.index("--output-file") + 1]).with_suffix(".json")
assert "--output-json-full" in sys.argv
out.write_text(json.dumps({{"transcription": [{{
    "text": " कैनोपी, कैलकुलेटर खोलो",
    "tokens": [{{"text": "[_BEG_]", "p": 0.01}}, {{"text": " कैनोपी, कैलकुलेटर खोलो", "p": 0.98}}],
}}]}}))
""")
            binary.chmod(0o700)
            with patch.dict(os.environ, {"CANOPY_WHISPER_BIN": str(binary),
                                         "CANOPY_OWNER_TOKEN": "fake-only",
                                         "CANOPY_WHISPER_MODEL": str(model)}, clear=True):
                self.voice.stt = configured_stt()
            self.start()
            self.voice.feed(1, SENTENCE)
            self.assertEqual(await asyncio.wait_for(self.commands.get(), 5), "कैलकुलेटर खोलो")
            self.assertTrue(model.read_text())
            self.assertFalse(Path(model.read_text()).exists())
