"""Authenticated pause races through the voice, review and checkpoint protocols."""
import asyncio
from unittest.mock import AsyncMock, patch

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

    async def test_resume_starts_at_first_sample_of_successful_attack(self):
        async def pending(**kw):
            await asyncio.Future()

        self.submit("live.start", **request(), live_corrections=True, correction_sequences=True)
        await self.read("live.state")
        await self.start_blocked_plan(pending)
        self.submit("task.pause")
        await self.read("task.pausing")
        await self.read("task.paused")
        self.stt.canned_text = "Canopy, resume"
        for seq, split in ((1, 960), (6, 240)):
            with self.subTest(split=split):
                # An isolated voiced frame followed by silence is not the attack.
                self.feed(seq, SPEECH[:960] + bytes(3 * 960))
                self.feed(seq + 1, SPEECH[:split])
                self.feed(seq + 2, SPEECH[split:split + 240])
                self.feed(seq + 3, SPEECH[split + 240:1920])
                self.feed(seq + 4, SPEECH[1920:] + bytes(26 * 960))
                self.assertEqual((await self.read("live.correction")).data,
                                 {"text": self.stt.canned_text, "first_seq": seq + 1, "last_seq": seq + 4})

    async def test_pause_final_identifies_speech_even_after_trailing_silence(self):
        async def pending(**kw):
            await asyncio.Future()

        self.submit("live.start", **request(), live_corrections=True, correction_sequences=True)
        await self.read("live.state")
        token = await self.start_blocked_plan(pending)
        self.submit("task.pause")
        await self.read("task.pausing")
        self.assertEqual((await self.read("task.paused")).data["resume_id"], token)
        self.stt.canned_text = "Canopy, actually use Saturday"
        self.feed(1, SPEECH)
        self.feed(2, SPEECH)
        self.feed(3, bytes(26 * 960))
        self.assertEqual((await self.read("live.correction")).data,
                         {"text": self.stt.canned_text, "first_seq": 1, "last_seq": 2})
        self.stt.canned_text = ""
        self.feed(4)
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        self.assertIn(token, self.server.paused)
        self.stt.canned_text = "Stop"
        self.feed(5)
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.assertNotIn(token, self.server.paused)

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

    async def test_wait_for_latest_five_is_only_an_addressed_correction(self):
        async def pending(**kw):
            await asyncio.Future()

        await self.listen()
        token = await self.start_blocked_plan(pending)
        self.stt.canned_text = "Wait, keep the latest five"
        self.feed(1)
        await self.read("task.pausing")
        self.assertEqual((await self.read("task.paused")).data, {"resume_id": token, "uncertain": False})
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        self.stt.canned_text = "Canopy, wait, keep the latest five"
        self.feed(2)
        self.assertEqual((await self.read("live.correction")).data["text"], self.stt.canned_text)
        self.assertIn(token, self.server.paused)
        self.assertTrue(self.socket.sent.empty())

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

    async def start_drawing(self, op="draw", *, enabled=True, drain=None, sequences=False):
        self.submit("live.start", **request(), live_corrections=True, stroke_revisions=enabled,
                    correction_sequences=sequences)
        await self.read("live.state")

        async def drawing(**kw):
            try:
                await self.session.desktop.execute(
                    {"kind": "canvas", "cmd_id": "a", "args": {"canvas_op": op}}, {})
            finally:
                if drain is not None:
                    await drain.wait()
            await self.session.desktop.execute(
                {"kind": "canvas", "cmd_id": "b", "args": {"canvas_op": op}}, {})

        await self.start_blocked_plan(drawing)
        self.assertEqual((await self.read("action.execute")).data["cmd_id"], "a")

    async def test_drawing_final_includes_only_its_voiced_packets(self):
        await self.start_drawing(sequences=True)
        self.stt.canned_text = "Canopy, a bit lower"
        self.feed(1, SPEECH)
        self.assertEqual((await self.read("live.stroke")).data, {"cmd_id": "a", "seq": 1})
        self.feed(2, SPEECH)
        self.feed(3, bytes(26 * 960))
        self.assertEqual((await self.read("live.stroke")).data,
                         {"cmd_id": "a", "seq": 1, "text": self.stt.canned_text, "first_seq": 1, "last_seq": 2})

    async def test_later_onset_cannot_relabel_recognition_in_progress(self):
        from canopy_brain.server import VoiceInput

        entered = asyncio.Event()
        snapshots = []

        async def delayed(voice, *args, **kwargs):
            try:
                entered.set()
                await asyncio.Future()
            except asyncio.CancelledError:
                snapshots.append(kwargs.get("packets"))
                raise

        with patch.object(VoiceInput, "_recognize", delayed):
            await self.start_drawing(sequences=True)
            self.feed(1)
            await self.read("live.stroke")
            await asyncio.wait_for(entered.wait(), 1)
            self.feed(2, SPEECH)
            self.assertEqual((await self.read("live.stroke")).data, {"cmd_id": "a", "seq": 2})
            self.assertEqual(snapshots, [(1, 1)])
        self.stt.canned_text = "Canopy, bigger"
        self.feed(3, bytes(26 * 960))
        self.assertEqual((await self.read("live.stroke")).data,
                         {"cmd_id": "a", "seq": 2, "text": self.stt.canned_text, "first_seq": 2, "last_seq": 2})

    async def test_drawing_binds_addressed_final_to_onset_without_pausing(self):
        await self.start_drawing()
        self.feed(1, SPEECH)
        self.assertEqual((await self.read("live.stroke")).data, {"seq": 1, "cmd_id": "a"})
        self.stt.transcribe.assert_not_awaited()
        self.stt.canned_text = "Canopy, a bit lower"
        self.feed(2, bytes(26 * 960))
        self.assertEqual((await self.read("live.stroke")).data,
                         {"seq": 1, "cmd_id": "a", "text": self.stt.canned_text})
        self.stt.canned_text = "make it bigger"
        self.feed(3)
        self.assertEqual((await self.read("live.stroke")).data, {"seq": 2, "cmd_id": "a"})
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        self.assertEqual(self.session.desktop.pending[0], "a")
        self.stt.canned_text = "Stop"
        self.feed(4)
        await self.read("live.stroke")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")

    async def test_drawing_paused_before_first_write_delivers_final_as_correction(self):
        await self.start_drawing()
        self.feed(1, SPEECH)
        self.assertEqual((await self.read("live.stroke")).data, {"cmd_id": "a", "seq": 1})
        # The Mac is awaiting approval and has no stroke plan to revise yet.
        self.submit("task.pause")
        await self.read("task.pausing")
        await self.read("task.paused")
        self.stt.canned_text = "Canopy, actually draw a cat"
        self.feed(2, bytes(26 * 960))
        self.assertEqual((await self.read("live.correction")).data, {"text": self.stt.canned_text})
        self.assertTrue(self.socket.sent.empty())

    async def test_drawing_final_waits_for_approval_pause_to_drain(self):
        from canopy_brain.server import VoiceInput

        release = asyncio.Event()
        final_arrived = asyncio.Event()

        def observe_final(*args, **kwargs):
            settled = kwargs["on_settled"]

            async def report_final(text, context, packets):
                final_arrived.set()
                return await settled(text, context, packets)

            return VoiceInput(*args, **{**kwargs, "on_settled": report_final})

        try:
            with patch("canopy_brain.server.VoiceInput", observe_final):
                await self.start_drawing(drain=release)
            self.feed(1, SPEECH)
            await self.read("live.stroke")
            self.submit("task.pause")
            await self.read("task.pausing")
            self.stt.canned_text = "Canopy, actually draw a cat"
            self.feed(2, bytes(26 * 960))
            await asyncio.wait_for(final_arrived.wait(), 1)
        finally:
            release.set()
        await self.read("task.paused")
        self.assertEqual((await self.read("live.correction")).data, {"text": self.stt.canned_text})
        self.assertTrue(self.socket.sent.empty())

    async def test_late_handwriting_final_does_not_retarget_next_command(self):
        await self.start_drawing("handwriting")
        self.feed(1, SPEECH)
        self.assertEqual((await self.read("live.stroke")).data["cmd_id"], "a")
        entered, release, settled = asyncio.Event(), asyncio.Event(), asyncio.Event()
        self.stt.canned_text = "Canopy, smaller"
        transcribe = self.stt.transcribe

        async def complete(*args, **kwargs):
            asyncio.current_task().add_done_callback(lambda _: settled.set())
            entered.set()
            await release.wait()
            return await transcribe(*args, **kwargs)

        self.stt.transcribe = complete
        self.feed(2, bytes(26 * 960))
        try:
            await asyncio.wait_for(entered.wait(), 1)
            receipt = self.session.desktop.pending[1]
            self.submit("action.result", cmd_id="a", ok=False, verified=False, message="fixture")
            done, _ = await asyncio.wait({receipt}, timeout=1)
            self.assertIn(receipt, done)
            self.assertEqual(receipt.result()["cmd_id"], "a")
            # An unrelated result provides an ordered socket barrier while STT is blocked.
            self.submit("action.result", cmd_id="never-issued", ok=False)
            self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
            self.assertTrue(self.socket.sent.empty())
        finally:
            release.set()
        await asyncio.wait_for(settled.wait(), 1)
        transcribe.assert_awaited_once()
        self.assertEqual((await self.read("action.execute")).data["cmd_id"], "b")
        self.feed(3, SPEECH)
        self.assertEqual((await self.read("live.stroke")).data, {"cmd_id": "b", "seq": 2})
        self.assertTrue(self.socket.sent.empty())

    async def test_unrelated_canvas_gesture_still_pauses_on_speech(self):
        await self.start_drawing("pan")
        self.feed(1, SPEECH)
        await self.read("task.pausing")

    async def test_old_client_drawing_still_pauses_on_speech(self):
        await self.start_drawing(enabled=False)
        self.feed(1, SPEECH)
        await self.read("task.pausing")
