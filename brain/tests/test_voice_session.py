"""In-memory connection tests use real protocol framing, VAD and dispatch."""

import asyncio
import math
import struct
import sys
import unittest
from functools import partial
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.audio import FakeStreamingSTT
from canopy_brain.audio.stream import VoiceInput
from canopy_brain.protocol import Envelope, MediaKind, encode_media_frame, make_owner_proof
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


class TestVoiceSession(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.socket = Socket()
        self.server = CanopyBrainServer(owner_token="test-owner", action_timeout=2)
        self.stt = FakeStreamingSTT("नीचे स्क्रॉल करो", "hi")
        self.stt.transcribe = AsyncMock(wraps=self.stt.transcribe)
        self.enterContext(patch("canopy_brain.server.VoiceInput", partial(VoiceInput, stt=self.stt)))
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        self.addAsyncCleanup(self.disconnect)
        self.socket.inbox.put_nowait(Envelope("session.create", {
            "mode": "drive", "target_app": "com.apple.TextEdit", "drive_consent": True,
            "owner_nonce": "test-voice-session", "owner_proof": make_owner_proof("test-owner", "test-voice-session"),
        }).to_json())
        self.sid = (await self.read("session.created")).session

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
