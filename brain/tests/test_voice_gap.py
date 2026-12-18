"""Discontinuous microphone input must never authorize an old or partial request."""
import asyncio
from unittest import IsolatedAsyncioTestCase
from unittest.mock import AsyncMock

if __package__:
    from .test_voice_session import CLIP, SPEECH, VoiceSessionFixture
else:
    from test_voice_session import CLIP, SPEECH, VoiceSessionFixture

from canopy_brain.audio import FakeStreamingSTT, STTResult
from canopy_brain.audio.stream import VoiceInput
from canopy_brain.live import LiveSession

QUIET = bytes(960)


class VoiceGapTests(IsolatedAsyncioTestCase):
    def setUp(self):
        self.live = LiveSession()
        self.live.start()
        self.commands = []
        self.errors = []
        self.stt = FakeStreamingSTT("कैनोपी, नीचे स्क्रॉल करो", "hi")
        self.voice = VoiceInput(
            self.live, stt=self.stt, on_interrupt=AsyncMock(),
            on_command=AsyncMock(side_effect=self.commands.append),
            on_error=AsyncMock(side_effect=self.errors.append),
        )
        self.assertTrue(self.voice.start("hi"))
        self.addAsyncCleanup(self.voice.stop)

    async def drain(self):
        jobs = tuple(self.voice._jobs)
        await asyncio.wait_for(asyncio.gather(*jobs, return_exceptions=True), 2)
        for job in jobs:
            if not job.cancelled():
                job.result()

    async def delayed_result(self, seq, packet, *, failure=False):
        started, release = asyncio.Event(), asyncio.Event()

        async def transcribe(*args, **kwargs):
            started.set()
            try:
                await release.wait()
            except asyncio.CancelledError:
                pass  # A backend may still return even after cancellation.
            if failure:
                raise RuntimeError("private backend failure")
            return STTResult("Canopy, type secret", "en", 0, "fake")

        self.stt.transcribe = transcribe
        self.voice.feed(1, CLIP)
        await asyncio.wait_for(started.wait(), 1)
        self.voice.feed(seq, packet)
        release.set()
        await self.drain()
        self.assertEqual(self.commands, [])
        self.assertEqual(len(self.errors), 1)
        self.assertIn("repeat", self.errors[0].lower())
        self.assertNotIn("secret", self.errors[0])
        self.assertNotIn("private", self.errors[0])

    async def test_missing_correction_packet_invalidates_pending_transcript(self):
        await self.delayed_result(3, CLIP)

    async def test_malformed_pcm_invalidates_pending_transcript(self):
        await self.delayed_result(2, b"x")

    async def test_empty_pcm_invalidates_pending_transcript(self):
        await self.delayed_result(2, b"")

    async def test_oversized_pcm_invalidates_pending_transcript(self):
        await self.delayed_result(2, QUIET * 51)

    async def test_late_failure_cannot_replace_retry_message(self):
        await self.delayed_result(3, CLIP, failure=True)

    async def test_short_pause_after_gap_cannot_turn_tail_into_command(self):
        self.voice.feed(1, SPEECH)
        self.voice.feed(3, QUIET * 4 + CLIP)
        await self.drain()
        self.assertEqual(self.commands, [])
        self.assertEqual(len(self.errors), 1)
        self.voice.feed(4, CLIP)
        await self.drain()
        self.assertEqual(self.commands, ["नीचे स्क्रॉल करो"])

    async def test_duplicate_and_reordered_packets_preserve_pending_request(self):
        self.voice.feed(4, CLIP)
        self.voice.feed(4, b"x")
        self.voice.feed(3, CLIP)
        await self.drain()
        self.assertEqual(self.commands, ["नीचे स्क्रॉल करो"])
        self.assertEqual(self.errors, [])

    async def test_gap_before_transcription_preserves_interrupt_and_skips_backend(self):
        entered, release = asyncio.Event(), asyncio.Event()

        async def interrupt():
            entered.set()
            await release.wait()

        self.voice.on_interrupt = interrupt
        self.stt.transcribe = AsyncMock(wraps=self.stt.transcribe)
        self.voice.feed(1, CLIP)
        await asyncio.wait_for(entered.wait(), 1)
        self.voice.feed(3, QUIET * 25)
        release.set()
        await self.drain()
        self.assertFalse(self.voice._interrupt.cancelled())
        self.stt.transcribe.assert_not_called()
        self.assertEqual(len(self.errors), 1)
        self.voice.feed(4, CLIP)
        await self.drain()
        self.assertEqual(self.commands, ["नीचे स्क्रॉल करो"])

    async def test_new_turn_after_full_silence_supersedes_queued_warning(self):
        self.voice.feed(1, SPEECH)
        self.voice.feed(3, QUIET * 24)
        self.voice.feed(4, QUIET + CLIP)
        await self.drain()
        self.assertEqual(self.commands, ["नीचे स्क्रॉल करो"])
        self.assertEqual(self.errors, [])

    async def test_gap_cannot_cancel_or_retry_an_already_submitted_command(self):
        entered, release = asyncio.Event(), asyncio.Event()

        async def submit(text):
            entered.set()
            await release.wait()
            self.commands.append(text)

        self.voice.on_command = submit
        self.voice.feed(1, CLIP)
        await asyncio.wait_for(entered.wait(), 1)
        self.voice.feed(3, CLIP)
        release.set()
        await self.drain()
        self.assertEqual(self.commands, ["नीचे स्क्रॉल करो"])
        self.assertEqual(self.errors, [])

    async def test_repeated_damage_then_stop_suppresses_queued_warning(self):
        self.voice.feed(1, SPEECH)
        self.voice.feed(2, b"x")
        self.voice.feed(3, b"x")
        await self.voice.stop()
        self.assertEqual(self.errors, [])
        self.assertEqual(self.commands, [])


class VoiceGapProtocolTests(VoiceSessionFixture):
    async def test_one_written_warning_then_fresh_command(self):
        await self.listen()
        self.feed(1, SPEECH)
        self.feed(3, b"x")
        self.feed(4, b"x")
        self.feed(5, CLIP)
        error = await self.read("error")
        self.assertEqual(error.data["code"], "voice_error")
        self.assertIn("repeat", error.data["message"].lower())
        self.stt.transcribe.assert_not_called()
        self.feed(6)
        action = await self.read("action.execute")
        self.assertEqual(action.data["kind"], "scroll")
        self.submit("action.result", cmd_id=action.data["cmd_id"], ok=True,
                    verified=True, evidence="Synthetic scroll changed")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["commands_verified"], 1)
        await self.read("budget.update")
        self.stt.transcribe.assert_awaited_once()
