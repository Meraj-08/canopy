"""Continuous voice safety across authenticated WebSocket, STT, AX and review boundaries."""

import asyncio
import math
import struct
from unittest.mock import ANY, AsyncMock, patch

if __package__:
    from .test_voice_session import CLIP, VoiceSessionFixture
else:
    from test_voice_session import CLIP, VoiceSessionFixture

from canopy_brain.audio import STTResult
from canopy_brain.audio.stream import VoiceInput
from canopy_brain.live import Subgoal


class TestContinuousVoiceSafety(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started", "voice.observe"]}
    app = "com.apple.TextEdit"
    scope = "3818c6fe-5841-43bb-b15f-8feebe09c201"
    editor = {
        "ref": 3, "role": "AXTextArea", "label": "Draft", "focused": True,
        "enabled": True, "secure": False, "frame": [0, 0, 800, 500],
    }

    def recognition(self, text, *, confidence=0.99, partial=False):
        self.stt.transcribe.return_value = STTResult(text, "auto", 0, "fixture", partial, confidence)

    def observe(self, request, *, elements=None, **overrides):
        data = dict(request_id=request, active_app=self.app, scope_id=self.scope,
                    scan_status="complete", elements=[self.editor] if elements is None else elements)
        self.submit("ax.result", **{**data, **overrides})

    async def assert_no_action(self):
        # A deliberately unrelated result is an ordered socket barrier.
        self.submit("action.result", cmd_id="never-issued", ok=False)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.assertTrue(self.socket.sent.empty())
        self.assertIsNone(self.session.desktop.pending)
        self.assertFalse(self.session.tasks)

    async def test_bystander_low_confidence_and_ambiguous_speech_never_reach_ax_or_planner(self):
        self.session.run_task = AsyncMock()
        await self.listen()
        for seq, (text, confidence, reply) in enumerate((
            ("Open Safari.", 0.99, "Start with “Canopy” and repeat, or type your request."),
            ("Canopy, open Safari.", None, "I couldn’t verify the speech. Record again or type your request."),
            ("कैनोपी, सफारी खोलो।", 0.81, "कृपया अपना अनुरोध लिखकर पुष्टि करें।"),
            ("Canopy, shayad Safari kholo.", 0.99, "Apni request likhkar confirm karein."),
            ("कैनोपी, माँ, सफारी खोलो।", 0.99, "कृपया अपना अनुरोध लिखकर पुष्टि करें।"),
            ("Canopy, isko kholo.", 0.99, "Apni request likhkar confirm karein."),
        ), 1):
            with self.subTest(text=text):
                self.recognition(text, confidence=confidence)
                self.feed(seq)
                notice = await self.read("error")
                self.assertEqual(notice.data, {"code": "voice_feedback", "message": reply})
                await self.assert_no_action()
        self.session.run_task.assert_not_called()

    async def test_measured_noise_rejects_high_confidence_command(self):
        # VAD can identify 2.6× floor as speech, while the router requires 3×.
        def wave(amplitude):
            return struct.pack("<480h", *(round(amplitude * math.sin(i * math.pi / 40)) for i in range(480)))

        self.recognition("Canopy, open Safari.", confidence=0.99)
        await self.listen()
        for seq, amplitude in enumerate((350, 700, 1000, 1000), 1):
            self.feed(seq, wave(amplitude) * 45)
        self.feed(5, wave(2750) * 10 + bytes(26 * 960))
        self.assertEqual((await self.read("error")).data["message"], "The microphone audio was unclear. Try a quieter spot or type your request.")
        self.stt.transcribe.assert_awaited_once()
        await self.assert_no_action()

    async def test_deterministic_hinglish_command_reaches_only_fresh_observation(self):
        self.recognition("Hey Canopy, Safari kholo")
        self.session.run_task = AsyncMock(return_value={"task": {"status": "preview"}})
        await self.listen()
        self.feed(1)
        request = (await self.read("ax.query")).data["request_id"]
        self.session.run_task.assert_not_called()
        self.observe(request)
        await self.read("task.started")
        await self.read("task.updated")
        await self.read("budget.update")
        self.session.run_task.assert_awaited_once_with("Safari kholo", speech_start_ns=ANY)

    async def test_written_clarification_allows_a_fresh_addressed_retry_on_the_same_socket(self):
        self.session.run_task = AsyncMock(return_value={"task": {"status": "preview"}})
        await self.listen()
        self.recognition("Canopy, open Calculator", confidence=0.63)
        self.feed(1)
        notice = (await self.read("error")).data
        self.assertEqual(notice["code"], "voice_feedback")
        self.assertIn("couldn’t verify the words", notice["message"])
        self.assertTrue(self.session.mic_authorized)
        await self.assert_no_action()

        self.recognition("Canopy, open Calculator")
        self.feed(2)
        request = (await self.read("ax.query")).data["request_id"]
        self.session.run_task.assert_not_called()
        self.observe(request)
        await self.read("task.started")
        await self.read("task.updated")
        await self.read("budget.update")
        self.session.run_task.assert_awaited_once_with("open Calculator", speech_start_ns=ANY)

    async def test_polite_dictation_of_stop_is_reviewed_as_literal_only(self):
        self.recognition("Canopy, please type the word stop")
        self.session.run_task = AsyncMock()
        await self.listen()
        self.feed(1)
        request = (await self.read("ax.query")).data["request_id"]
        self.observe(request)
        await self.read("task.started")
        review = (await self.read("confirm.request")).data
        self.assertEqual(review["command"]["args"], {"text": "stop"})
        self.assertIsNone(self.session.desktop.pending)
        self.assertTrue(self.session.mic_authorized)
        self.submit("confirm.reply", review_id=review["review_id"], approved=False,
                    target_app=self.app, elements=[self.editor])
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "declined")
        await self.read("budget.update")
        self.session.run_task.assert_not_called()

    async def test_literal_dictation_cannot_become_planner_commands(self):
        literal = 'Open Safari; then cancel.  शुक्रिया'
        self.recognition(f"Canopy, dictate {literal}")
        self.session.run_task = AsyncMock()
        await self.listen()
        self.feed(1)
        request = (await self.read("ax.query")).data["request_id"]
        self.observe("wrong-request")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.observe(request)
        await self.read("task.started")
        review = (await self.read("confirm.request")).data
        self.assertEqual(review["editor_ref"], self.editor["ref"])
        self.assertEqual(review["command"]["args"], {"text": literal})
        self.assertNotIn("permit", review["command"])
        self.assertIsNone(self.session.desktop.pending)
        self.submit("confirm.reply", review_id=review["review_id"], approved=True,
                    target_app=self.app, elements=[self.editor])
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "type")
        self.assertEqual(action["args"], {"text": literal})
        self.assertEqual(action["permit"]["target_app"], self.app)
        self.submit("ax.elements", cmd_id=action["cmd_id"], active_app=self.app,
                    scope_id=self.scope, elements=[self.editor])
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="AX readback")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")
        await self.read("budget.update")
        self.session.run_task.assert_not_called()
        await self.assert_no_action()

    async def test_dictation_requires_fresh_unique_nonsecure_scoped_editor(self):
        self.submit("ax.elements", active_app=self.app, elements=[self.editor])
        self.submit("live.start", dictation=True)
        await self.read("live.state")
        self.recognition("Meeting kal barah baje hai.")
        cases = (
            {"elements": []},
            {"elements": [self.editor, {**self.editor, "ref": 4}]},
            {"elements": [{**self.editor, "secure": True}]},
            {"elements": [{**self.editor, "ambiguous": True}]},
            {"elements": [{k: v for k, v in self.editor.items() if k != "secure"}]},
            {"scan_status": "truncated"},
            {"scope_id": None},
            {"scope_revoked": True},
        )
        for seq, overrides in enumerate(cases, 1):
            with self.subTest(overrides=overrides):
                self.feed(seq)
                key = (await self.read("ax.query")).data["request_id"]
                self.observe(key, **overrides)
                self.assertEqual((await self.read("error")).data, {
                    "code": "voice_error", "message": "Apni request likhkar confirm karein.",
                })
                await self.assert_no_action()
        self.feed(len(cases) + 1)
        key = (await self.read("ax.query")).data["request_id"]
        self.observe(key)
        await self.read("task.started")
        review = (await self.read("confirm.request")).data
        self.assertEqual(review["command"]["args"]["text"], "Meeting kal barah baje hai.")
        self.submit("confirm.reply", review_id=review["review_id"], approved=True,
                    target_app=self.app, elements=[{**self.editor, "focused": False}])
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        await self.read("budget.update")
        await self.assert_no_action()

    async def test_partial_stop_bypasses_confidence_and_revokes_capture(self):
        for text, reply in [
            ("Stop now", "Stopped."),
            ("कैनोपी, रुको", "रोक दिया गया है।"),
            ("Canopy, ruko abhi", "Rok diya gaya hai."),
        ]:
            with self.subTest(text=text):
                self.recognition(text, confidence=None, partial=True)
                await self.listen()
                self.feed(1)
                stop = await self.read("live.state")
                self.assertEqual(stop.data, {
                    "state": "stopped", "reason": "voice_stop", "control": "stop_task", "message": reply,
                })
                self.assertFalse(self.session.mic_authorized)
                self.feed(2)
                await self.assert_no_action()
        self.assertEqual(self.stt.transcribe.await_count, 3)

    async def test_spoken_stop_does_not_wait_for_cancelled_planner_cleanup(self):
        planning, cleaning, release = asyncio.Event(), asyncio.Event(), asyncio.Event()

        async def slow_plan(*args, **kwargs):
            planning.set()
            try:
                await asyncio.Event().wait()
            except asyncio.CancelledError:
                cleaning.set()
                await release.wait()
                return {"task": {"status": "completed"}}

        self.session.run_task = slow_plan
        self.recognition("कैनोपी, रुको", confidence=0.01)
        await self.listen()
        self.submit("input.text.append", text="Find my notes")
        await self.read("task.started")
        await asyncio.wait_for(planning.wait(), 1)
        try:
            self.feed(1)
            await asyncio.wait_for(cleaning.wait(), 1)
            while True:
                event = await asyncio.wait_for(self.socket.sent.get(), 1)
                if event.type == "live.state":
                    break
                self.assertEqual(event.type, "task.updated")
                self.assertEqual(event.data["task"]["status"], "stopped")
            self.assertEqual(event.data["state"], "stopped")
            self.assertEqual(event.data["message"], "रोक दिया गया है।")
            self.assertFalse(self.session.mic_authorized)
        finally:
            release.set()
        await self.assert_no_action()

    async def test_active_date_correction_routes_to_existing_live_goal_only(self):
        await self.listen()
        goal = self.session.live.begin_goal([Subgoal("note", "find", "Notes", "Meeting on {date}")], date="Monday")
        self.assertEqual(goal.revision, 1)
        for seq, phrase in enumerate((
            "Canopy, no one is here",
            "Canopy, no, switch to Notes",
            "Canopy, no, just send it to Bob",
            "Canopy, no, now delete the file",
            "Canopy, nahi, file delete karo",
            "कैनोपी, नहीं, भेज दो",
            "Canopy, no, click Pay now",
            "Canopy, nahi, Notes mein likho",
        ), 1):
            with self.subTest(phrase=phrase):
                self.recognition(phrase)
                self.feed(seq)
                self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
                self.assertEqual(goal.date, "Monday")
                self.assertEqual(goal.revision, 1)
                await self.assert_no_action()

        self.recognition("Canopy, nahi Friday kar do")
        self.feed(9)
        async with asyncio.timeout(1):
            while goal.date != "Friday":
                await asyncio.sleep(0)
        self.assertEqual(goal.revision, 2)
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        await self.assert_no_action()

    async def test_no_stop_and_nahi_ruko_stop_real_voice_input_on_active_goal(self):
        for phrase in ("no, cancel the task", "no stop", "nahi ruko", "Canopy, band karo, Safari kholo"):
            with self.subTest(phrase=phrase):
                await self.listen()
                goal = self.session.live.begin_goal([Subgoal("note", "find", "Notes", "Meeting on {date}")], date="Monday")
                self.recognition(phrase)
                self.feed(1)
                stopped = (await self.read("live.state")).data
                self.assertEqual(stopped["state"], "stopped")
                self.assertFalse(self.session.mic_authorized)
                self.assertEqual(goal.date, "Monday")
                self.assertEqual(goal.revision, 1)
                await self.assert_no_action()

    async def test_repeated_empty_packet_emits_single_gap_notice(self):
        await self.listen()
        self.feed(1, CLIP[:960 * 5])
        self.feed(2, b"")
        self.feed(2, b"")
        self.feed(3, b"")
        notice = (await self.read("error")).data
        self.assertEqual(notice, {"code": "voice_feedback", "message": "Audio interrupted briefly. Please repeat if needed."})
        await self.assert_no_action()

    async def test_packet_gap_discards_pending_result_even_if_transcriber_returns_on_cancel(self):
        entered, cancelled = asyncio.Event(), asyncio.Event()

        async def blocked(*args, **kwargs):
            entered.set()
            try:
                await asyncio.Event().wait()
            except asyncio.CancelledError:
                cancelled.set()
                return STTResult("Canopy, open Safari", "en", 0, "fixture", confidence=0.99)

        self.stt.transcribe.side_effect = blocked
        await self.listen()
        self.feed(1, CLIP)
        await asyncio.wait_for(entered.wait(), 1)
        self.feed(3, bytes(26 * 960))
        await asyncio.wait_for(cancelled.wait(), 1)
        gap_notice = (await self.read("error")).data
        self.assertEqual(gap_notice, {"code": "voice_feedback", "message": "Audio interrupted briefly. Please repeat if needed."})
        await self.assert_no_action()

    async def test_short_gap_in_continuous_listening_warns_once_and_recovers_after_silence(self):
        self.recognition("Canopy, open Safari")
        self.session.run_task = AsyncMock(return_value={"task": {"status": "preview"}})
        await self.listen()
        self.feed(1, CLIP[:960 * 5])
        self.feed(3, CLIP[:960 * 5])
        self.feed(5, CLIP[:960 * 5])
        gap_notice = (await self.read("error")).data
        self.assertEqual(gap_notice, {"code": "voice_feedback", "message": "Audio interrupted briefly. Please repeat if needed."})
        self.assertTrue(self.session.mic_authorized)
        self.feed(6, bytes(26 * 960))
        self.feed(7, CLIP)
        request = (await self.read("ax.query")).data["request_id"]
        self.observe(request)
        await self.read("task.started")
        await self.read("task.updated")
        await self.read("budget.update")
        self.session.run_task.assert_awaited_once_with("open Safari", speech_start_ns=ANY)

    async def test_missing_capture_fails_closed_and_replays_do_not_extend_the_deadline(self):
        with patch.object(VoiceInput, "INITIAL_AUDIO_TIMEOUT", 0.1):
            await self.listen()
            self.feed(1, b"x")  # Bad media must not count as capture.
            self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
            self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.assertFalse(self.session.mic_authorized)
        self.feed(2)
        await self.assert_no_action()
        self.stt.transcribe.assert_not_called()

        with patch.object(VoiceInput, "AUDIO_GAP_TIMEOUT", 0.1), patch.object(
            VoiceInput, "_arm_audio_deadline", autospec=True, side_effect=VoiceInput._arm_audio_deadline,
        ) as arm:
            await self.listen()
            self.feed(3, bytes(960))
            self.feed(3, CLIP)
            notice = (await self.read("live.state")).data
            self.assertEqual(notice["state"], "stopped")
            self.assertIn("Microphone audio stopped", notice["message"])
            self.assertEqual([call.args[1] for call in arm.call_args_list], [VoiceInput.INITIAL_AUDIO_TIMEOUT, 0.1])
        await self.assert_no_action()
        self.stt.transcribe.assert_not_called()

    async def test_capture_gap_retires_pending_dictation_review(self):
        self.recognition("Canopy, dictate Meeting at noon.")
        with patch.object(VoiceInput, "AUDIO_GAP_TIMEOUT", 0.3):
            await self.listen()
            self.feed(1)
            key = (await self.read("ax.query")).data["request_id"]
            self.observe(key)
            await self.read("task.started")
            review = (await self.read("confirm.request")).data
            self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
            stopped = (await self.read("live.state")).data
            self.assertEqual(stopped["state"], "stopped")
            self.assertIn("Microphone audio stopped", stopped["message"])
        self.submit("confirm.reply", review_id=review["review_id"], approved=True,
                    target_app=self.app, elements=[self.editor])
        self.assertEqual((await self.read("error")).data["code"], "unexpected_review")
        self.feed(2)
        await self.assert_no_action()
        self.assertFalse(self.session.mic_authorized)
        self.stt.transcribe.assert_awaited_once()

    async def test_empty_transcript_has_written_feedback_and_keeps_listening(self):
        self.recognition(" \n ")
        self.submit("live.start", language_hint="en")
        await self.read("live.state")
        self.feed(1)
        self.assertIn("No speech was recognized", (await self.read("error")).data["message"])
        self.assertTrue(self.session.mic_authorized)
        await self.assert_no_action()

    async def test_provider_failure_stops_capture_with_private_written_feedback(self):
        self.stt.transcribe.side_effect = RuntimeError("private provider response")
        await self.listen()
        self.feed(1)
        stopped = (await self.read("live.state")).data
        self.assertEqual(stopped["state"], "stopped")
        self.assertIn("Speech recognition failed", stopped["message"])
        self.assertNotIn("private", stopped["message"])
        self.assertFalse(self.session.mic_authorized)
        self.feed(2)
        await self.assert_no_action()
        self.stt.transcribe.assert_awaited_once()
