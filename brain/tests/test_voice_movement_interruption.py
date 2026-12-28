"""Voice races at the dispatch boundary. No native events or UI timing are inferred."""

import asyncio

from test_voice_route import request
from test_voice_session import CLIP, SPEECH, VoiceSessionFixture


SILENCE = CLIP[len(SPEECH):]


class TestVoiceMovementInterruption(VoiceSessionFixture):
    options = {
        **VoiceSessionFixture.options,
        "revoked_tasks": [],
        "capabilities": ["task.started", "voice.observe", "voice.route.v1", "task.progress",
                         "capture.invalidation", "act.general.v1"],
    }

    async def start_motion(self, kind="canvas"):
        self.submit("live.start", **request(), live_corrections=True, stroke_revisions=True,
                    correction_sequences=True)
        await self.read("live.state")

        # Replace planning only. A second dispatch exposes accidental continuation.
        async def plan(**kwargs):
            args = {"canvas_op": "draw"} if kind == "canvas" else {}
            for cmd_id in ("first", "next"):
                await self.session.desktop.execute({"kind": kind, "cmd_id": cmd_id, "args": args}, {})

        self.session.router.stream_plan = plan
        self.submit("ax.elements", active_app=self.options["target_app"], window_id=41,
                    scope_id="11111111-1111-1111-1111-111111111111", scan_status="complete", elements=[])
        self.submit("input.text.append", text="Prepare a draft then check Friday")
        await self.read("task.started")
        await self.read("task.progress")
        action = await self.read("action.execute")
        self.assertEqual((action.data["kind"], action.data["cmd_id"]), (kind, "first"))
        self.receipt = self.session.desktop.pending[1]

    async def stopped(self, reason):
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        state = (await self.read("live.state")).data
        self.assertEqual((state["state"], state["reason"]), ("stopped", reason))
        self.assertFalse(self.session.mic_authorized)
        return state

    async def late_receipt(self):
        self.submit("action.result", cmd_id="first", ok=True, verified=True, evidence="Late readback")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.assertTrue(self.receipt.cancelled())
        self.assertIsNone(self.session.desktop.pending)
        self.assertTrue(self.socket.sent.empty())

    async def test_repeated_stop_and_late_success(self):
        await self.start_motion()
        self.stt.canned_text = "Stop"
        self.feed(1)
        await self.read("live.stroke")
        await self.stopped("voice_stop")
        self.feed(2)
        self.submit("live.stop")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        await self.late_receipt()
        self.stt.transcribe.assert_awaited_once()

    async def test_hindi_stop_after_drawing_advanced(self):
        await self.start_motion()
        self.feed(1, SPEECH)
        self.assertEqual((await self.read("live.stroke")).data["cmd_id"], "first")
        self.submit("action.result", cmd_id="first", ok=True, verified=True, evidence="Readback")
        self.assertEqual((await self.read("action.execute")).data["cmd_id"], "next")
        second = self.session.desktop.pending[1]
        self.stt.canned_text = "कैनोपी, रुको"
        self.feed(2, SILENCE)
        await self.stopped("voice_stop")
        self.assertTrue(second.cancelled())

    async def test_hinglish_stop_during_drawing(self):
        await self.start_motion()
        self.stt.canned_text = "Canopy, ruko abhi"
        self.feed(1)
        await self.read("live.stroke")
        await self.stopped("voice_stop")
        await self.late_receipt()

    async def test_wait_pauses_reviewed_drag_before_final(self):
        await self.start_motion("reviewed_drag")
        self.feed(1, SPEECH)
        await self.read("task.pausing")
        await self.read("task.paused")
        self.assertTrue(self.receipt.cancelled())
        self.stt.transcribe.assert_not_awaited()
        self.stt.canned_text = "Canopy, wait"
        self.feed(2, SILENCE)
        self.assertEqual((await self.read("live.correction")).data,
                         {"text": "Canopy, wait", "first_seq": 1, "last_seq": 1})
        self.assertIsNone(self.session.desktop.pending)

    async def test_addressed_wait_stays_bound_to_current_drawing(self):
        # The Mac handles the pause from live.stroke, not a new planner turn.
        await self.start_motion()
        for seq, text in enumerate(("Canopy, wait", "कैनोपी, एक मिनट", "Canopy, thoda ruko"), 1):
            with self.subTest(text=text):
                self.stt.canned_text = text
                self.feed(seq)
                onset = {"cmd_id": "first", "seq": seq}
                self.assertEqual((await self.read("live.stroke")).data, onset)
                self.assertEqual((await self.read("live.stroke")).data,
                                 {**onset, "text": text, "first_seq": seq, "last_seq": seq})

    async def test_continue_started_before_pause_keeps_old_packet_range(self):
        await self.start_motion()
        self.feed(1, SPEECH)
        await self.read("live.stroke")
        self.submit("task.pause")
        await self.read("task.pausing")
        await self.read("task.paused")
        self.assertTrue(self.receipt.cancelled())
        # LocalVoicePause.accepts needs the onset, not the later silence packet.
        self.stt.canned_text = "Canopy, continue"
        self.feed(2, SILENCE)
        self.assertEqual((await self.read("live.correction")).data,
                         {"text": self.stt.canned_text, "first_seq": 1, "last_seq": 1})
        self.assertIsNone(self.session.desktop.pending)
        self.assertTrue(self.socket.sent.empty())

    async def test_consent_loss_during_delayed_continue(self):
        await self.start_motion()
        entered = asyncio.Event()
        cancelled = asyncio.Event()
        self.stt.canned_text = "Canopy, continue"
        transcribe = self.stt.transcribe

        async def delayed(*args, **kwargs):
            entered.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                cancelled.set()
                return await transcribe(*args, **kwargs)

        self.stt.transcribe = delayed
        self.feed(1)
        await self.read("live.stroke")
        await asyncio.wait_for(entered.wait(), 1)
        self.submit("ax.elements", mic_authorized=False)
        state = await self.stopped("client_stop")
        self.assertEqual(state["message"], "Microphone access revoked.")
        await self.late_receipt()
        self.assertTrue(cancelled.is_set())
