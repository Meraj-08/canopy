"""Authenticated pause races through the voice, review and checkpoint protocols."""
import asyncio
from unittest.mock import AsyncMock

from test_voice_route import request
from test_voice_session import SPEECH, VoiceSessionFixture


class TestLiveCorrections(VoiceSessionFixture):
    options = {
        **VoiceSessionFixture.options,
        "revoked_tasks": [],
        "capabilities": ["task.started", "voice.observe", "voice.route.v1", "task.progress",
                         "capture.invalidation", "act.general.v1"],
    }

    async def listen(self):
        self.submit("live.start", **request(), live_corrections=True)
        await self.read("live.state")

    async def start_blocked_plan(self, plan):
        self.session.router.stream_plan = plan
        self.submit("ax.elements", active_app=self.options["target_app"], window_id=41,
                    scope_id="11111111-1111-1111-1111-111111111111", scan_status="complete", elements=[])
        self.submit("input.text.append", text="Prepare a draft then check Friday")
        await self.read("task.started")
        return (await self.read("task.progress")).data["id"]

    async def test_barge_in_fences_before_final_speech_and_discards_old_turn(self):
        entered = asyncio.Event()
        cancelled = asyncio.Event()

        async def pending(**kw):
            entered.set()
            try:
                await asyncio.Future()
            finally:
                cancelled.set()

        await self.listen()
        token = await self.start_blocked_plan(pending)
        await asyncio.wait_for(entered.wait(), 1)
        self.feed(1, SPEECH)
        await self.read("task.pausing")
        self.assertEqual((await self.read("task.paused")).data, {"resume_id": token, "uncertain": False})
        self.assertTrue(cancelled.is_set())
        self.stt.transcribe.assert_not_awaited()
        self.submit("confirm.reply", review_id="old", approved=True)
        self.submit("input.text.append", text="open Notes")
        self.submit("task.resume", resume_id=token, text="resume")
        self.stt.canned_text = "Canopy, actually use Saturday"
        self.feed(2, bytes(26 * 960))
        self.assertEqual((await self.read("live.correction")).data["text"], self.stt.canned_text)
        self.assertIn(token, self.server.paused)
        self.assertTrue(self.socket.sent.empty())

        self.stt.canned_text = "Resume"
        self.feed(3)
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        self.stt.canned_text = "Canopy, resume"
        self.feed(4)
        await self.read("live.correction")
        self.stt.canned_text = "Stop"
        self.feed(5)
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.assertNotIn(token, self.server.paused)

    async def test_stop_during_pause_drain_revokes_checkpoint(self):
        draining = asyncio.Event()
        release = asyncio.Event()
        self.addCleanup(release.set)

        async def pending(**kw):
            try:
                await asyncio.Future()
            finally:
                draining.set()
                await release.wait()

        token = await self.start_blocked_plan(pending)
        self.submit("task.pause")
        try:
            await self.read("task.pausing")
            await asyncio.wait_for(draining.wait(), 1)
            self.submit("task.dismiss")
            await self.read("task.updated")
        finally:
            release.set()
        self.assertNotIn(token, self.server.paused)

    async def test_pause_with_pending_native_effect_blocks_checkpoint_and_late_ack(self):
        self.session.router.stream_plan = AsyncMock()
        self.submit("input.text.append", text="scroll down")
        await self.read("task.started")
        action = await self.read("action.execute")
        self.submit("task.pause")
        await self.read("task.pausing")
        self.assertEqual((await self.read("task.paused")).data, {"resume_id": None, "uncertain": True})
        self.submit("action.result", cmd_id=action.data["cmd_id"], ok=True, verified=True)
        self.submit("task.dismiss")
        await self.read("task.updated")
        self.assertFalse(self.server.paused)
