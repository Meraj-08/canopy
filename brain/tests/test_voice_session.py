"""In-memory connection tests use real protocol framing, VAD and dispatch."""

import asyncio
import math
import struct
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.audio import FakeStreamingSTT
from canopy_brain.protocol import Envelope, MediaKind, encode_media_frame, make_owner_proof
from canopy_brain.providers import ProviderSpec
from canopy_brain.server import CanopyBrainServer

SPEECH = struct.pack("<480h", *(int(14000 * math.sin(i * math.pi / 40)) for i in range(480))) * 10
CLIP = SPEECH + bytes(26 * 960)


class Socket:
    def __init__(self):
        self.inbox = asyncio.Queue()
        self.sent = asyncio.Queue()

    async def __aiter__(self):
        while (msg := await self.inbox.get()) is not None:
            yield msg

    async def send(self, wire):
        self.sent.put_nowait(Envelope.from_json(wire))


class VoiceSessionFixture(unittest.IsolatedAsyncioTestCase):
    options = {"mode": "drive", "target_app": "com.apple.TextEdit", "drive_consent": True}

    async def asyncSetUp(self):
        self.socket = Socket()
        self.server = CanopyBrainServer(owner_token="test-owner", action_timeout=2,
                                        providers=[ProviderSpec("ollama", "fixture")])
        self.stt = FakeStreamingSTT("कैनोपी, नीचे स्क्रॉल करो", "hi")
        self.stt.transcribe = AsyncMock(wraps=self.stt.transcribe)
        self.enterContext(patch("canopy_brain.server.route.prepare", return_value=self.stt))
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        self.addAsyncCleanup(self.disconnect)
        self.socket.inbox.put_nowait(Envelope("session.create", {
            **self.options,
            "owner_nonce": "test-voice-session", "owner_proof": make_owner_proof("test-owner", "test-voice-session"),
        }).to_json())
        created = await self.read("session.created")
        self.created = created
        self.sid = created.session
        self.session = self.server.sessions[self.sid]
        self.assertEqual("task.started" in created.data["capabilities"],
                         "task.started" in self.options.get("capabilities", []))

    async def disconnect(self):
        self.socket.inbox.put_nowait(None)
        await asyncio.wait_for(self.handler, 2)
        self.assertFalse(self.server.sessions)

    def submit(self, kind, **data):
        self.socket.inbox.put_nowait(Envelope(kind, data, session=self.sid).to_json())

    def feed(self, seq, samples=CLIP):
        self.socket.inbox.put_nowait(encode_media_frame(MediaKind.AUDIO_IN, samples, seq))

    async def read(self, expected):
        event = await asyncio.wait_for(self.socket.sent.get(), 1)
        self.assertEqual(event.type, expected, event.data)
        return event

    async def listen(self):
        self.submit("live.start", language_hint="hi")
        self.assertEqual((await self.read("live.state")).data["state"], "listening")

class TestVoiceSession(VoiceSessionFixture):
    async def test_hindi_voice_requires_verified_action_result(self):
        await self.listen()
        self.feed(1)
        action = await self.read("action.execute")
        self.assertEqual(action.data["kind"], "scroll")
        self.assertEqual(action.session, self.sid)
        self.assertIn("permit", action.data)
        self.submit("action.result", cmd_id=action.data["cmd_id"], ok=True,
                    verified=True, evidence="AX scroll position changed")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], "completed")
        self.assertEqual(task["commands_verified"], 1)
        await self.read("budget.update")

    async def test_no_audio_before_activation_or_after_stop(self):
        self.feed(1)
        await self.listen()
        self.submit("live.stop")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.feed(2)
        # This ordered exchange is a barrier for all previously submitted audio.
        self.submit("undo.request")
        await self.read("undo.result")
        self.stt.transcribe.assert_not_called()

    async def test_barge_in_cancels_pending_action_before_transcription_and_refuses_late_ack(self):
        await self.listen()
        self.feed(1)
        first = await self.read("action.execute")
        self.feed(2, SPEECH)
        stopped = (await self.read("task.updated")).data["task"]
        self.assertEqual(stopped["status"], "stopped")
        self.stt.transcribe.assert_awaited_once()
        self.submit("action.result", cmd_id=first.data["cmd_id"], ok=True,
                    verified=True, evidence="Late evidence")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.stt.canned_text = "रुको"
        self.feed(3, bytes(26 * 960))
        self.submit("live.stop")
        await self.read("live.state")
        self.assertTrue(self.socket.sent.empty())

    async def test_correction_retires_approval_before_replacement(self):
        await self.listen()
        editor = dict(ref=1, role="AXTextArea", label="Draft", frame=[0, 0, 800, 500],
                      enabled=True, focused=True, secure=False)
        app = self.options["target_app"]
        self.submit("ax.elements", active_app=app, elements=[editor])
        self.submit("input.text.append", text="type send email")
        first = (await self.read("confirm.request")).data
        self.feed(1, SPEECH)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.submit("confirm.reply", review_id=first["review_id"], approved=True,
                    target_app=app, elements=[editor])
        self.assertEqual((await self.read("error")).data["code"], "unexpected_review")
        self.assertIsNone(self.session.desktop.pending)
        self.submit("ax.elements", active_app=app, elements=[editor])
        self.submit("input.text.append", text="type send email tomorrow")
        second = (await self.read("confirm.request")).data
        self.assertNotEqual(first["review_id"], second["review_id"])
        self.assertNotIn("permit", second["command"])

    async def test_dismiss_during_recognition_cancels_work(self):
        started = asyncio.Event()
        cancelled = asyncio.Event()

        async def blocked(*args, **kwargs):
            started.set()
            try:
                await asyncio.Event().wait()
            finally:
                cancelled.set()

        self.stt.transcribe = blocked
        await self.listen()
        self.feed(1)
        await asyncio.wait_for(started.wait(), 1)
        self.submit("task.dismiss")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        await asyncio.wait_for(cancelled.wait(), 1)
        self.assertTrue(self.socket.sent.empty())


class TestTaskLifecycle(VoiceSessionFixture):
    options = {"mode": "background", "capabilities": ["task.started"]}
    editor = "com.apple.TextEdit"

    async def begin_speech(self):
        self.submit("ax.elements", active_app=self.editor, elements=[])
        await self.listen()
        self.feed(1)
        started = await self.read("task.started")
        self.assertEqual(started.data, {"mode": "background", "target_app": self.editor})
        action = await self.read("action.execute")
        self.assertEqual(action.data["permit"]["target_app"], self.editor)
        return action.data["cmd_id"]

    async def test_background_speech_rejects_unsolicited_and_replayed_snapshots(self):
        cmd = await self.begin_speech()
        self.submit("ax.elements", active_app="com.apple.Notes", elements=[])
        self.socket.inbox.put_nowait(encode_media_frame(MediaKind.SCREEN_FRAME, b"wrong-window", 1))
        self.submit("input.text.append", text="scroll up")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertEqual((await self.read("error")).data["code"], "busy")
        self.assertEqual(self.session.active_app, self.editor)
        self.assertIsNone(self.session.latest_frame_jpeg)
        self.assertEqual(self.session.observation_id, 1)
        for command_id in ("unrelated", cmd, cmd):
            self.submit("ax.elements", active_app=self.editor, elements=[], cmd_id=command_id)
        for _ in range(2):
            self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertEqual(self.session.observation_id, 2)
        self.submit("action.result", cmd_id=cmd, ok=True, verified=True, evidence="AX scroll changed")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")
        await self.read("budget.update")
        self.submit("ax.elements", active_app="com.apple.Notes", elements=[], cmd_id=cmd)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertEqual(self.session.active_app, self.editor)

    async def test_different_app_after_action_cancels_background_task_and_clears_target(self):
        cmd = await self.begin_speech()
        self.submit("ax.elements", active_app="com.apple.Notes", elements=[], cmd_id=cmd)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.assertIsNone(self.session.active_app)
        self.assertIsNone(self.session.desktop.pending)
        self.submit("action.result", cmd_id=cmd, ok=True, verified=True, evidence="Late result")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.submit("ax.elements", active_app="com.apple.Notes", elements=[])
        self.submit("input.text.append", text="scroll up")
        self.assertEqual((await self.read("task.started")).data["target_app"], "com.apple.Notes")
        self.assertEqual((await self.read("action.execute")).data["permit"]["target_app"], "com.apple.Notes")
        self.submit("task.dismiss")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")

    async def test_stop_during_voice_dispatch_terminates_and_rejects_late_observation(self):
        cmd = await self.begin_speech()
        self.submit("live.stop")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.submit("ax.elements", active_app=self.editor, elements=[], cmd_id=cmd)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertEqual(self.session.observation_id, 1)

    async def test_no_success_from_unscoped_or_missing_observation(self):
        cmd = await self.begin_speech()
        unscoped = Envelope("ax.elements", dict(cmd_id=cmd, active_app=self.editor, elements=[]))
        self.socket.inbox.put_nowait(unscoped.to_json())
        self.assertEqual((await self.read("error")).data["code"], "no_session")
        self.submit("action.result", cmd_id=cmd, ok=True, verified=True, evidence="No observation")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "unverified")

    async def test_undo_starts_before_dispatch_and_requires_fresh_observation(self):
        self.submit("ax.elements", active_app=self.editor, elements=[])
        self.submit("input.text.append", text="move TextEdit left")
        await self.read("task.started")
        move = (await self.read("action.execute")).data["cmd_id"]
        self.submit("ax.elements", cmd_id=move, active_app=self.editor, elements=[])
        self.submit("action.result", cmd_id=move, ok=True, verified=True, evidence="AX position and size matched")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")
        await self.read("budget.update")
        self.submit("undo.request")
        await self.read("task.started")
        undo = (await self.read("action.execute")).data
        self.assertEqual(undo["args"]["position"], "undo")
        self.assertEqual(undo["args"]["value"], move)
        self.submit("ax.elements", cmd_id=undo["cmd_id"], active_app=self.editor, elements=[])
        self.submit("action.result", cmd_id=undo["cmd_id"], ok=True, verified=True, dispatch_certainty="observed_effect",
                    evidence="AX original window position and size restored")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "verified")
        await self.read("budget.update")

    async def test_planner_failure_and_empty_undo_each_end_the_busy_state(self):
        self.submit("ax.elements", active_app=self.editor, elements=[])
        self.session.run_task = AsyncMock(side_effect=RuntimeError("private details"))
        self.submit("input.text.append", text="some request")
        await self.read("task.started")
        failed = (await self.read("task.updated")).data["task"]
        self.assertEqual(failed["status"], "failed")
        self.assertNotIn("private details", failed["summary"])
        await self.read("budget.update")
        self.submit("undo.request")
        await self.read("task.started")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "undo_empty")
        await self.read("budget.update")


class TestGuideMarkers(VoiceSessionFixture):
    options = {"mode": "guide", "capabilities": ["task.started"]}
    revision = "3818c6fe-5841-43bb-b15f-8feebe09c201"

    async def guide(self, commands, expected=None):
        self.session.router.stream_plan = AsyncMock(return_value=("fake", commands, 0))
        self.submit("input.text.append", text="Show the requested control")
        await self.read("task.started")
        if expected:
            marker = await self.read("overlay.draw")
            self.assertEqual(marker.data, {"element": 7, "kind": expected,
                                            "coordinate_space": "ax_element",
                                            "guidance_revision": self.revision})
        await self.read("task.updated")
        await self.read("budget.update")

    def observe(self, revision, secure=False):
        self.submit("ax.elements", active_app="com.apple.TextEdit", guidance_revision=revision,
                    elements=[{"ref": 7, "role": "AXButton", "label": "Find", "secure": secure}])

    async def test_one_observation_one_turn(self):
        self.observe(self.revision)
        await self.guide(["box #7"], "box")
        await self.guide(["box #7"])
        self.observe(self.revision)
        await self.guide(["ellipse #7", "clear", "circle #7"], "circle")

    async def ink(self, commands, expected=0):
        self.session.router.stream_plan = AsyncMock(return_value=("fake", commands, 0))
        self.submit("input.text.append", text="Show the requested control")
        await self.read("task.started")
        markers = [(await self.read("overlay.draw")).data for _ in range(expected)]
        # The next event must be the outcome, so no extra ink was sent.
        await self.read("task.updated")
        await self.read("budget.update")
        return markers

    async def test_ink_moves_by_id_erases_and_stays_anchored(self):
        self.observe(self.revision)
        markers = await self.ink([
            'text #7 "press here" @note blue', "pen #7 0 0 500 1000", "marker #7 0 0 9 9 @gone",
            "erase @gone", 'text #7 "or here" @note'], expected=2)
        base = {"coordinate_space": "ax_element", "guidance_revision": self.revision, "element": 7}
        self.assertEqual(markers, [
            {**base, "kind": "pen", "id": "ink-1", "color": "red", "points": [0, 0, 500, 1000]},
            {**base, "kind": "text", "id": "@note", "color": "red", "text": "or here"}])

    async def test_unsafe_ink_is_suppressed(self):
        self.observe(self.revision)
        self.assertEqual(await self.ink(["pen 10 20 30 40", 'text 10 20 "loose"', "pen #9 0 0 5 5"]), [])
        self.observe(self.revision, secure=True)
        self.assertEqual(await self.ink(['text #7 "password"']), [])

    async def test_unsafe_or_unbound_draws_are_suppressed(self):
        for revision in (None, "bad", 123):
            self.observe(revision)
            await self.guide(["circle #7"])
        self.observe(self.revision)
        await self.guide(["box 10 20 30 40", "box #9"])
        self.observe(self.revision, secure=True)
        await self.guide(["box #7"])


class TestStalledShutdown(VoiceSessionFixture):
    async def check_shutdown(self, reason):
        transcribing, planning = asyncio.Event(), asyncio.Event()
        cleaning, cleaned, revoked = asyncio.Event(), asyncio.Event(), asyncio.Event()

        async def stalled(*args, **kwargs):
            transcribing.set()
            try:
                await asyncio.Event().wait()
            finally:
                cleaning.set()
                await asyncio.sleep(5)
                cleaned.set()

        async def late_plan(*args, **kwargs):
            planning.set()
            try:
                await asyncio.Event().wait()
            except asyncio.CancelledError:
                revoked.set()
                # An uncooperative provider tries to continue after cancellation.
                return "test:late", ["scroll 0 0 0 -100"], 0

        self.stt.transcribe = stalled
        self.session.router.stream_plan = late_plan
        await self.listen()
        self.feed(1)
        await asyncio.wait_for(transcribing.wait(), 1)
        self.submit("input.text.append", text="find the weather widget")
        await asyncio.wait_for(planning.wait(), 1)
        with patch.object(self.session.permits, "issue", wraps=self.session.permits.issue) as grants:
            if reason == "disconnect":
                self.socket.inbox.put_nowait(None)
            else:
                self.submit(reason)
            await asyncio.wait_for(asyncio.gather(cleaning.wait(), revoked.wait()), 1)
            self.assertFalse(cleaned.is_set())
            self.assertEqual(self.session.stopped, reason != "live.stop")
            if reason != "disconnect":
                self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
            if reason == "live.stop":
                self.assertEqual((await self.read("live.state")).data["state"], "stopped")
            await asyncio.wait_for(cleaned.wait(), 6)
            await self.disconnect()
            grants.assert_not_called()
            self.assertTrue(self.socket.sent.empty())

    async def test_live_stop(self):
        await self.check_shutdown("live.stop")

    async def test_task_dismiss(self):
        await self.check_shutdown("task.dismiss")

    async def test_disconnect(self):
        await self.check_shutdown("disconnect")
