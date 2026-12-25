"""An exact scroll may start in the closing pause. Nothing else may. No mic, model or desktop."""

import asyncio
import math
import struct
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from canopy_brain.audio import LocalWhisperSTT, STTResult
from canopy_brain.audio.stream import EARLY_OPPOSITES, VoiceInput, early_command
from canopy_brain.instant import match_instant_command
from canopy_brain.live import LiveSession, LiveState
from test_voice_session import VoiceSessionFixture

NOTE = struct.pack("<480h", *(int(14000 * math.sin(i * math.pi / 40)) for i in range(480)))
SPEECH, QUIET = NOTE * 10, bytes(960)
PAUSE, END = QUIET * 14, QUIET * 20  # Past the 200 ms look, then past the end of speech.


class Script:
    """Returns one transcript per call, in order, and counts the calls."""

    def __init__(self, *texts):
        self.texts = list(texts)
        self.calls = 0

    async def transcribe(self, pcm16, *, sample_rate, language_hint):
        self.calls += 1
        text = self.texts.pop(0) if len(self.texts) > 1 else self.texts[0]
        if isinstance(text, Exception):
            raise text
        return STTResult(text, "en", 1.0, "fake", confidence=0.99)


class TestAllowList(unittest.TestCase):
    def test_only_whole_scroll_commands_qualify(self):
        for text in ["scroll down", "Scroll up.", "नीचे स्क्रॉल करो", "oopar scroll karo"]:
            self.assertIsNotNone(early_command(text), text)
        for text in ["", "scroll", "scroll down and send it", "don't scroll down", "open Safari", "undo",
                     "press Send", "scroll to the bottom", "type scroll down", "stop"]:
            self.assertIsNone(early_command(text), text)

    def test_every_early_command_has_an_exact_opposite(self):
        for intent, text in EARLY_OPPOSITES.items():
            other = match_instant_command(text)
            self.assertEqual(EARLY_OPPOSITES[other.intent] and early_command(EARLY_OPPOSITES[other.intent]), intent)
            forward = match_instant_command(EARLY_OPPOSITES[other.intent]).commands[0].args
            self.assertEqual(forward["dy"], -other.commands[0].args["dy"])


class TestEarlyInput(unittest.IsolatedAsyncioTestCase):
    async def make(self, *texts, accept=True, retract=True, dictation=False):
        self.live = LiveSession()
        self.log = []
        self.stt = Script(*texts)

        async def early(text):
            self.log.append(("early", text))
            return accept

        async def note(kind, text):
            self.log.append((kind, text))

        self.voice = VoiceInput(
            self.live, stt=self.stt, on_interrupt=AsyncMock(),
            on_command=lambda t: note("command", t), on_error=lambda t: note("error", t),
            on_stop=lambda t: note("stop", t), on_early=early,
            on_early_retract=(lambda t: note("retract", t)) if retract else None)
        self.addAsyncCleanup(self.voice.stop)
        self.live.start()
        self.assertTrue(self.voice.start("en", dictation=dictation))
        self.seq = 0

    async def say(self, samples):
        self.seq += 1
        self.voice.feed(self.seq, samples)
        for _ in range(12):
            await asyncio.sleep(0)

    async def test_it_starts_in_the_pause_and_runs_once(self):
        await self.make("Canopy, scroll down")
        await self.say(SPEECH + PAUSE)
        self.assertEqual(self.log, [("early", "scroll down")])
        await self.say(END)
        self.assertEqual(self.log, [("early", "scroll down")])
        self.assertEqual(self.stt.calls, 1)  # The end of speech reuses the words.

    async def test_other_requests_wait_for_the_end_and_reuse_the_words(self):
        await self.make("Canopy, open Safari")
        await self.say(SPEECH + PAUSE)
        self.assertEqual(self.log, [])
        await self.say(END)
        self.assertEqual(self.log, [("command", "open Safari")])
        self.assertEqual(self.stt.calls, 1)

    async def test_more_words_take_it_back_before_the_real_request(self):
        await self.make("Canopy, scroll down", "Canopy, open Safari")
        await self.say(SPEECH + PAUSE)
        await self.say(SPEECH + PAUSE)
        self.assertEqual(self.log, [("early", "scroll down")])  # Never a second early step in one utterance.
        await self.say(END)
        self.assertEqual(self.log, [("early", "scroll down"), ("retract", "scroll up"), ("command", "open Safari")])

    async def test_a_refused_early_step_runs_normally(self):
        await self.make("Canopy, scroll down", accept=False)
        await self.say(SPEECH + PAUSE)
        await self.say(END)
        self.assertEqual(self.log, [("early", "scroll down"), ("command", "scroll down")])

    async def test_stop_wins_in_the_pause_or_after_an_early_step(self):
        await self.make("Canopy, scroll down", "Stop")
        await self.say(SPEECH + PAUSE)
        await self.say(SPEECH + PAUSE)
        await self.say(END)
        self.assertEqual([kind for kind, _ in self.log], ["early", "stop"])

        await self.make("Canopy, scroll down")
        await self.say(SPEECH)
        self.live.stop()
        await self.say(PAUSE + END)
        self.assertEqual(self.log, [])
        self.assertEqual(self.live.state, LiveState.STOPPED)

    async def test_a_gap_or_new_target_drops_it(self):
        await self.make("Canopy, scroll down")
        await self.say(SPEECH + QUIET * 5)
        self.voice.supersede()
        await self.say(PAUSE)
        self.assertEqual((self.log, self.stt.calls), ([], 0))

    async def test_dictation_and_missing_retraction_never_start_early(self):
        await self.make("scroll down", dictation=True)
        await self.say(SPEECH + PAUSE)
        self.assertEqual((self.log, self.stt.calls), ([], 0))
        await self.make("Canopy, scroll down", retract=False)
        await self.say(SPEECH + PAUSE)
        self.assertEqual((self.log, self.stt.calls), ([], 0))

    async def test_a_failed_guess_is_silent_and_the_end_tries_again(self):
        await self.make(RuntimeError("busy"), "Canopy, scroll down")
        await self.say(SPEECH + PAUSE)
        self.assertEqual(self.log, [])
        await self.say(END)
        self.assertEqual(self.log, [("command", "scroll down")])
        self.assertEqual(self.stt.calls, 2)


class LocalScript(Script, LocalWhisperSTT):
    def __init__(self, *texts):
        Script.__init__(self, *texts)

    transcribe = Script.transcribe


class TestEarlySession(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started", "voice.observe"]}

    async def ready(self, *texts):
        self.stt = LocalScript(*texts)
        self.enterContext(patch("canopy_brain.server.route.prepare", return_value=self.stt))
        await self.listen()

    async def scroll(self, dy, verified=True):
        """One complete spoken scroll: fresh observation, permit, then the native result."""
        query = await self.read("ax.query")
        self.submit("ax.result", request_id=query.data["request_id"], active_app="com.apple.TextEdit", elements=[])
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual((action["kind"], action["args"]["dy"]), ("scroll", dy))
        self.assertIn("permit", action)
        self.submit("ax.elements", active_app="com.apple.TextEdit", elements=[], cmd_id=action["cmd_id"])
        self.submit("action.result", cmd_id=action["cmd_id"], ok=verified, verified=verified, evidence="AX scroll")
        await self.read("task.updated")
        await self.read("budget.update")

    async def settle(self):
        for _ in range(20):
            await asyncio.sleep(0)

    async def test_an_early_scroll_uses_the_whole_permitted_path_once(self):
        await self.ready("Canopy, scroll down")
        self.feed(1, SPEECH + PAUSE)
        await self.scroll(-420)
        self.feed(2, END)
        await self.settle()
        self.assertTrue(self.socket.sent.empty())

    async def test_a_changed_request_reverses_a_proven_scroll_first(self):
        await self.ready("Canopy, scroll down", "Canopy, scroll up")
        self.feed(1, SPEECH + PAUSE)
        await self.scroll(-420)
        self.feed(2, SPEECH + PAUSE + END)
        await self.scroll(420)  # Taken back.
        await self.scroll(420)  # What was asked.

    async def test_an_unproven_scroll_is_not_reversed(self):
        await self.ready("Canopy, scroll down", "Canopy, scroll up")
        self.feed(1, SPEECH + PAUSE)
        query = await self.read("ax.query")
        self.submit("ax.result", request_id=query.data["request_id"])
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        self.feed(2, SPEECH + PAUSE + END)
        await self.scroll(420)
        await self.settle()
        self.assertTrue(self.socket.sent.empty())

    async def test_stop_during_an_early_scroll_ends_it(self):
        await self.ready("Canopy, scroll down")
        self.feed(1, SPEECH + PAUSE)
        await self.read("ax.query")
        self.submit("live.stop")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.feed(2, END)
        await self.settle()
        self.assertTrue(self.socket.sent.empty())


class TestEarlyPreview(VoiceSessionFixture):
    options = {"mode": "dry-run", "capabilities": ["task.started", "voice.observe"]}

    async def test_a_mode_that_cannot_act_never_starts_early(self):
        self.stt = LocalScript("Canopy, scroll down")
        self.enterContext(patch("canopy_brain.server.route.prepare", return_value=self.stt))
        await self.listen()
        self.feed(1, SPEECH + PAUSE)
        for _ in range(20):
            await asyncio.sleep(0)
        self.assertTrue(self.socket.sent.empty())


if __name__ == "__main__":
    unittest.main()
