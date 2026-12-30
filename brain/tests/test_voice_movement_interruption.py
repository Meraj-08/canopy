"""Voice races at the dispatch boundary. No native events or UI timing are inferred."""

import asyncio
from unittest.mock import AsyncMock, Mock, patch
from uuid import uuid4

from canopy_brain.commands import parse_command
from canopy_brain.protocol import AXElement, Envelope, make_owner_proof
from canopy_brain.storage.journal import ActionJournal, JournalStatus

from test_voice_route import request
from test_voice_session import CLIP, SPEECH, Socket, VoiceSessionFixture


SILENCE = CLIP[len(SPEECH):]


class TestVoiceMovementInterruption(VoiceSessionFixture):
    options = {
        **VoiceSessionFixture.options,
        "revoked_tasks": [],
        "capabilities": ["task.started", "voice.observe", "voice.route.v1", "task.progress",
                         "capture.invalidation", "act.general.v1"],
    }

    async def listen_for_motion(self, *, dictation=False):
        self.submit("live.start", **request(), live_corrections=True, stroke_revisions=True,
                    correction_sequences=True, dictation=dictation)
        await self.read("live.state")

    async def start_motion(self, kind="canvas", *, dictation=False):
        await self.listen_for_motion(dictation=dictation)
        await self.begin_task(kind)

    async def begin_task(self, kind, commands=("first", "next"), *, operation="draw", followup=None, elements=()):
        # Replace planning only. A second dispatch exposes accidental continuation.
        async def plan(**kwargs):
            args = {"canvas_op": operation} if kind == "canvas" else {}
            for cmd_id in commands:
                await self.session.desktop.execute({"kind": kind, "cmd_id": cmd_id, "args": args}, {})

            if followup:
                await followup()

        self.session.router.stream_plan = plan
        self.submit("ax.elements", active_app=self.options["target_app"], window_id=41,
                    scope_id="11111111-1111-1111-1111-111111111111", scan_status="complete", elements=list(elements))
        self.submit("input.text.append", text="Prepare a draft then check Friday")
        await self.read("task.started")
        self.progress_id = (await self.read("task.progress")).data["id"]
        action = await self.read("action.execute")
        self.assertEqual((action.data["kind"], action.data["cmd_id"]), (kind, commands[0]))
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

    async def test_only_spoken_task_stop_carries_control_on_first_terminal_event(self):
        await self.start_motion()
        self.stt.canned_text = "Stop"
        self.feed(1)
        await self.read("live.stroke")
        self.assertEqual((await self.read("task.updated")).data["control"], "stop_task")
        self.assertNotIn("control", (await self.read("live.state")).data)
        await self.late_receipt()

    async def test_mic_off_does_not_carry_task_stop_or_submit_text(self):
        await self.listen_for_motion()
        self.stt.canned_text = "Mic off."
        self.feed(1)
        state = (await self.read("live.state")).data
        self.assertEqual(state["control"], "mic_off")
        self.assertEqual(state["state"], "stopped")
        self.assertFalse(self.session.mic_authorized)
        self.assertTrue(self.socket.sent.empty())

    async def test_controls_only_rejects_speech_without_observation_or_task(self):
        self.submit("live.start", **request(), controls_only=True)
        self.assertTrue((await self.read("live.state")).data["controls_only"])
        for seq, text in enumerate(("Canopy, resume", "Canopy, scroll down"), 1):
            self.stt.canned_text = text
            self.feed(seq)
            feedback = (await self.read("error")).data
            self.assertEqual(feedback["code"], "voice_feedback")
            self.assertIn("Type Resume", feedback["message"])
            self.assertTrue(self.session.mic_authorized)
            self.assertFalse(self.session.tasks)
            self.assertTrue(self.socket.sent.empty())
        self.stt.canned_text = "Stop"
        self.feed(3)
        self.assertEqual((await self.read("live.state")).data["control"], "stop_task")

    async def test_controls_only_final_is_recording_bound_and_never_a_task(self):
        recording = request()
        self.submit("live.start", **recording, controls_only=True, takeover_controls=True)
        self.assertTrue((await self.read("live.state")).data["controls_only"])
        for seq, text in enumerate(('“Continue”', "they said resume", "Continue and send", "yes",
                                    "Canopy, approve", "Actually, use Friday", "Continue?",
                                    "Continue", "Canopy, resume.", "Canopy, actually, use Friday"), 1):
            self.stt.canned_text = text
            self.feed(seq)
            if seq <= 7:
                self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
            else:
                self.assertEqual((await self.read("live.takeover")).data, {
                    "first_seq": seq, "last_seq": seq, "recording_id": recording["voice_route"]["recording_id"],
                    "control": "resume" if seq < 10 else "actually, use Friday"})
            self.assertFalse(self.session.tasks)
            self.assertTrue(self.socket.sent.empty())
        self.stt.canned_text = "Mic off."
        self.feed(11)
        self.assertEqual((await self.read("live.state")).data["control"], "mic_off")

    async def test_controls_drain_rejects_unfinished_speech(self):
        self.submit("live.start", **request(), controls_only=True, takeover_controls=True)
        await self.read("live.state")
        self.feed(1, SPEECH)
        self.submit("live.controls.drain", token=str(uuid4()))
        self.assertEqual((await self.read("error")).data["code"], "voice_unavailable")
        self.assertTrue(self.socket.sent.empty())

    async def test_controls_drain_settles_positive_without_dispatch(self):
        self.submit("live.start", **request(), controls_only=True, takeover_controls=True)
        await self.read("live.state")
        self.stt.canned_text = "Continue"
        self.feed(1)
        token = str(uuid4())
        self.submit("live.controls.drain", token=token)
        self.assertEqual((await self.read("live.takeover")).data["control"], "resume")
        self.assertEqual((await self.read("live.controls.drained")).data, {"token": token})
        self.assertFalse(self.session.tasks)

    async def test_controls_drain_never_acknowledges_pending_stop(self):
        self.submit("live.start", **request(), controls_only=True, takeover_controls=True)
        await self.read("live.state")
        self.stt.canned_text = "Stop"
        self.feed(1)
        self.submit("live.controls.drain", token=str(uuid4()))
        self.assertEqual((await self.read("live.state")).data["control"], "stop_task")
        self.assertEqual((await self.read("error")).data["code"], "voice_unavailable")
        self.assertTrue(self.socket.sent.empty())

    async def supersede_control(self, first, second):
        self.submit("live.start", **request(), controls_only=True, takeover_controls=True)
        await self.read("live.state")
        transcribe = self.stt.transcribe
        entered = asyncio.Event()

        async def delayed(*args, **kwargs):
            result = await transcribe(*args, **kwargs)
            if not entered.is_set():
                entered.set()
                await asyncio.Future()
            return result

        self.stt.transcribe = delayed
        self.stt.canned_text = first
        self.feed(1)
        await asyncio.wait_for(entered.wait(), 1)
        self.stt.canned_text = second
        self.feed(2)

    async def test_controls_drain_rejects_superseded_stop(self):
        await self.supersede_control("Stop", "Continue")
        self.assertEqual((await self.read("live.takeover")).data["control"], "resume")
        for _ in range(2):
            self.submit("live.controls.drain", token=str(uuid4()))
            self.assertEqual((await self.read("error")).data["code"], "voice_unavailable")
        self.assertTrue(self.socket.sent.empty())
        self.assertFalse(self.session.tasks)

    async def test_controls_only_mic_off_supersedes_unsettled_continue(self):
        await self.supersede_control("Continue", "Mic off")
        self.assertEqual((await self.read("live.state")).data["control"], "mic_off")
        self.assertFalse(self.session.mic_authorized)
        self.assertFalse(self.session.tasks)

    async def test_controls_only_stop_supersedes_unsettled_continue(self):
        await self.supersede_control("Continue", "Stop")
        self.assertEqual((await self.read("live.state")).data["control"], "stop_task")
        self.assertTrue(self.socket.sent.empty())
        self.assertFalse(self.session.tasks)

    def test_controls_only_rejects_ambient_or_unverified_intent(self):
        from canopy_brain.audio.utterance import VoiceContext
        from canopy_brain.guardrails import VoiceEvidence
        from canopy_brain.server import _takeover_control
        good = VoiceEvidence(.98, .15, .01)
        for context in [VoiceContext(), VoiceContext(good, bystander=True), VoiceContext(good, dictating=True),
                        VoiceContext(VoiceEvidence(.5, .15, .01)), VoiceContext(VoiceEvidence(.98, .15, .1))]:
            self.assertIsNone(_takeover_control("Continue", context))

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

    async def finish_first(self):
        self.submit("action.result", cmd_id="first", ok=True, verified=True, evidence="Readback")
        # Let the pending dispatch consume its receipt before recognition / Mac pause.
        done, _ = await asyncio.wait({self.receipt}, timeout=1)
        self.assertIn(self.receipt, done)
        # Record a violation without losing the subsequent cancellation evidence.
        dispatched = []
        while not self.socket.sent.empty():
            dispatched.append((await self.read("action.execute")).data["cmd_id"])
        return dispatched

    async def test_hindi_stop_in_recognition_blocks_next_dispatch(self):
        await self.start_motion()
        entered, release = asyncio.Event(), asyncio.Event()
        transcribe = self.stt.transcribe
        self.stt.canned_text = "कैनोपी, रुको"

        async def delayed(*args, **kwargs):
            entered.set()
            await release.wait()
            return await transcribe(*args, **kwargs)

        self.stt.transcribe = delayed
        self.feed(1, SPEECH)
        self.assertEqual((await self.read("live.stroke")).data["cmd_id"], "first")
        transcribe.assert_not_awaited()
        self.feed(2, SILENCE)
        try:
            await asyncio.wait_for(entered.wait(), 1)
            dispatched = await self.finish_first()
        finally:
            release.set()
        await self.stopped("voice_stop")
        transcribe.assert_awaited_once()
        self.assertIsNone(self.session.desktop.pending)
        self.assertEqual(dispatched, [], "Dispatched while Hindi final was unresolved")

    async def test_addressed_wait_for_me_before_receipt_releases_next_drawing_once(self):
        await self.check_early_release("Canopy, wait for me")

    async def test_hold_on_tight_before_receipt_releases_next_drawing_once(self):
        await self.check_early_release("Canopy, hold on tight")

    async def check_early_release(self, text):
        await self.start_motion()
        await self.check_non_controls((text,))
        self.submit("action.result", cmd_id="first", ok=True, verified=True, evidence="Readback")
        self.assertEqual((await self.read("action.execute")).data["cmd_id"], "next")
        self.assertTrue(self.socket.sent.empty())

    async def reconnect(self):
        await self.disconnect()
        self.stt.transcribe.reset_mock()
        self.socket = Socket()
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        nonce = str(uuid4())
        self.socket.inbox.put_nowait(Envelope("session.create", {
            **self.options, "owner_nonce": nonce, "owner_proof": make_owner_proof("test-owner", nonce),
        }).to_json())
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]

    async def test_pause_with_reason_blocks_followup_in_both_receipt_orders(self):
        phrases = ("wait, that's wrong", "wait, wrong window", "wait, not that one",
                   "wait, the other one", "hold on, something is wrong", "pause, I need to check",
                   "wait, I made a mistake", "wait, don't do that", "एक मिनट, गलत है",
                   "ek minute, galat hai", "wait a bit", "pause for a minute",
                   "wait, this is ordinary speech", "wait, actually move left",
                   "wait for me, wrong window", "hold on tight, that is wrong",
                   "wait until I'm ready", "wait until I check this", "wait until I say so",
                   "please wait until I finish typing", "wait until I tell you to continue",
                   "wait until it finishes loading", "wait until tomorrow when I am ready",
                   "hang on, wrong window", "just wait until I finish", "thodi der ruko, galat hai",
                   "hang on to the rope until I check", "wait for me, please, wrong window",
                   "pause the music, actually move left", "wait for me to finish, please",
                   "pause the drawing, please, I need to check")
        for phrase in phrases:
            for early in (True, False):
                with self.subTest(phrase=phrase, early=early):
                    await self.reconnect()
                    text = "Canopy, " + phrase
                    if early:
                        await self.check_native_pause(text)
                    else:
                        await self.start_motion()
                        self.feed(1, SPEECH)
                        await self.read("live.stroke")
                        self.assertEqual(await self.finish_first(), [])
                        self.stt.canned_text = text
                        self.feed(2, SILENCE)
                        await self.read("task.pausing")
                        await self.read("task.paused")
                    self.submit("live.stop")
                    self.assertEqual((await self.read("live.state")).data["state"], "stopped")
                    self.assertTrue(self.socket.sent.empty())

    async def resume_and_inspect(self, token, planner, *, elements=()):
        await self.reconnect()
        self.session.router.stream_plan = planner
        target = dict(active_app=self.options["target_app"], window_id=41, scope_id=str(uuid4()),
                      scan_status="complete", elements=list(elements))
        self.submit("ax.elements", **target)
        self.submit("task.resume", resume_id=token, text="resume")
        await self.read("task.started")
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        self.assertNotIn(token, self.server.paused)
        planner.assert_not_awaited()
        self.submit("ax.elements", cmd_id=inspect["cmd_id"], **target)
        self.submit("action.result", cmd_id=inspect["cmd_id"], ok=True, verified=True,
                    dispatch_certainty="observed_effect", evidence="Inspected")
        await self.read("task.progress")
        return inspect, target

    async def test_wait_resume_on_fresh_connection_inspects_before_replanning(self):
        await self.check_resumable_wait("Canopy, wait")
        token = self.progress_id
        planner = AsyncMock(return_value=("local:fixture", ['say "Check"'], 1))
        await self.resume_and_inspect(token, planner)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "handoff")
        planner.assert_awaited_once()
        await self.read("budget.update")
        self.submit("task.resume", resume_id=token, text="resume")
        await self.read("task.started")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")
        planner.assert_awaited_once()

    async def test_reason_pause_resume_reviews_one_new_edit_without_drawing_replay(self):
        field = AXElement(1, "AXTextArea", "Draft", (0, 0, 800, 500), focused=True).safe_summary()
        await self.check_resumable_wait("Canopy, wait, I need to check", elements=[field])
        token = self.progress_id
        planner = AsyncMock(side_effect=[
            ("local:fixture", ['type "Friday"'], 1), ("local:fixture", ['say "Check"'], 1),
        ])
        inspect, target = await self.resume_and_inspect(token, planner, elements=[field])
        edit = (await self.read("action.execute")).data
        self.assertEqual((edit["kind"], edit["args"]["text"], edit["args"]["review"]),
                         ("type", "Friday", "required"))
        self.assertNotIn(edit["cmd_id"], ("first", inspect["cmd_id"]))
        self.submit("ax.elements", cmd_id=edit["cmd_id"], **target)
        self.submit("action.result", cmd_id=edit["cmd_id"], approved=True, ok=True, verified=True,
                    dispatch_certainty="observed_effect", evidence="AX selection replacement matched")
        update = (await self.read("task.updated")).data
        receipt, = update["results"]
        self.assertEqual((receipt["cmd_id"], receipt["approved"], receipt["status"]),
                         (edit["cmd_id"], True, "verified"))
        self.assertEqual(update["task"]["status"], "handoff")
        await self.read("budget.update")
        self.assertNotIn(token, self.server.paused)
        self.assertTrue(self.socket.sent.empty())

    async def test_stop_after_reason_pause_blocks_resume_on_new_connection(self):
        await self.check_resumable_wait("Canopy, wait, wrong window")
        token = self.progress_id
        self.stt.canned_text = "Stop"
        self.feed(3)
        self.assertEqual((await self.read("live.state")).data["reason"], "voice_stop")
        self.assertNotIn(token, self.server.paused)
        await self.reconnect()
        planner = self.session.router.stream_plan = AsyncMock()
        self.submit("ax.elements", active_app=self.options["target_app"], window_id=41,
                    scope_id=str(uuid4()), scan_status="complete", elements=[])
        self.submit("task.resume", resume_id=token, text="resume")
        await self.read("task.started")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")
        planner.assert_not_awaited()

    async def test_oversized_pause_reason_parks_without_forwarding(self):
        await self.check_pause_request_before_receipt("Canopy, wait, " + "wrong window " * 16)

    async def test_ordinary_wait_tails_release_once_in_both_receipt_orders(self):
        for phrase in ("please wait until tomorrow", "wait here", "wait a little longer",
                       "wait for the next bus", "pause music", "hold on tight!",
                       "wait a minute for me", "pause that song", "wait, stop by tomorrow",
                       "wait for me, please", "just wait for me please!", "please wait here for me",
                       "wait for the bus, please", "hold on tight please", "pause the music",
                       "please pause the song", "pause my music, please", "pause that video",
                       "wait, hold on tight", "wait, say stop", 'wait, "stop"'):
            for check in (self.check_early_release, self.check_late_release):
                with self.subTest(phrase=phrase, check=check.__name__):
                    await self.reconnect()
                    await check("Canopy, " + phrase)

    async def check_pause_request_before_receipt(self, text):
        await self.start_motion()
        self.stt.canned_text = text
        self.feed(1)
        await self.read("live.stroke")
        await self.read("task.pausing")
        await self.read("task.paused")
        self.assertTrue(self.receipt.cancelled())
        self.assertTrue(self.session.mic_authorized)
        self.submit("action.result", cmd_id="first", ok=True, verified=True, evidence="Late")
        self.submit("live.stop")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.assertIsNone(self.session.desktop.pending)
        self.assertTrue(self.socket.sent.empty())

    async def test_pause_aliases_park_in_both_receipt_orders(self):
        for phrase in ("hang on", "just wait", "thodi der ruko", "please hang on!",
                       "just wait, please", "thodi der ruko."):
            for check in (self.check_pause_request_before_receipt, self.check_resumable_wait):
                with self.subTest(phrase=phrase, check=check.__name__):
                    await self.reconnect()
                    await check("Canopy, " + phrase)

    async def test_pause_aliases_in_ordinary_speech_release_once(self):
        for text in ("Canopy, hang on to the rope", "Canopy, hang on tight",
                     "Canopy, just wait for me", 'Canopy, say "thodi der ruko"',
                     "I will just wait", "She said hang on", "He said thodi der ruko"):
            for check in (self.check_early_release, self.check_late_release):
                with self.subTest(text=text, check=check.__name__):
                    await self.reconnect()
                    await check(text)

    async def test_pause_aliases_in_dictation_do_not_interrupt(self):
        await self.start_motion(dictation=True)
        await self.check_non_controls(("Canopy, hang on", "Canopy, just wait", "Canopy, thodi der ruko"))

    async def test_pause_aliases_preserve_explicit_stop(self):
        for phrase in ("hang on, stop", "just wait stop", "thodi der ruko, band karo"):
            with self.subTest(phrase=phrase, early=True):
                await self.reconnect()
                await self.start_motion()
                self.stt.canned_text = "Canopy, " + phrase
                self.feed(1)
                await self.read("live.stroke")
                await self.stopped("voice_stop")
                await self.late_receipt()
            with self.subTest(phrase=phrase, early=False):
                await self.reconnect()
                await self.hold_process_command()
                self.stt.canned_text = "Canopy, " + phrase
                self.feed(2, SILENCE)
                await self.stopped("voice_stop")
                self.assert_unreserved()

    async def test_wait_minute_before_receipt(self):
        await self.check_pause_request_before_receipt("Canopy, wait a minute.")

    async def test_wait_minute_after_receipt(self):
        await self.check_resumable_wait("Canopy, wait a minute.")

    async def test_hold_second_before_receipt(self):
        await self.check_pause_request_before_receipt("Canopy, hold on a second.")

    async def test_hold_second_after_receipt(self):
        await self.check_resumable_wait("Canopy, hold on a second.")

    async def test_wait_please_before_receipt(self):
        await self.check_pause_request_before_receipt("Canopy, wait please.")

    async def test_wait_please_after_receipt(self):
        await self.check_resumable_wait("Canopy, wait please.")

    async def test_hindi_minute_before_receipt(self):
        await self.check_pause_request_before_receipt("Canopy, एक मिनट रुको")

    async def test_hindi_minute_after_receipt(self):
        await self.check_resumable_wait("Canopy, एक मिनट रुको")

    async def test_hinglish_minute_before_receipt(self):
        await self.check_pause_request_before_receipt("Canopy, ek minute ruko")

    async def test_hinglish_minute_after_receipt(self):
        await self.check_resumable_wait("Canopy, ek minute ruko")

    async def test_pause_it_before_receipt(self):
        await self.check_pause_request_before_receipt("Canopy, pause it")

    async def test_pause_it_after_receipt(self):
        await self.check_resumable_wait("Canopy, pause it")

    async def test_wait_tail_stop_before_receipt_cancels_and_rejects_late_success(self):
        await self.start_motion()
        self.stt.canned_text = "Canopy, wait, stop"
        self.feed(1)
        await self.read("live.stroke")
        await self.stopped("voice_stop")
        await self.late_receipt()

    async def test_wait_tail_stop_after_receipt_cancels_before_authorization(self):
        await self.hold_process_command()
        self.stt.canned_text = "Canopy, wait, stop!"
        self.feed(2, SILENCE)
        await self.stopped("voice_stop")
        self.assertNotIn(self.progress_id, self.server.paused)
        self.assert_unreserved()

    async def test_wait_tail_pause_before_receipt_holds_until_native_pause(self):
        await self.check_native_pause("Canopy, wait, hold on")

    async def test_wait_tail_pause_after_receipt_preserves_checkpoint(self):
        await self.check_resumable_wait("Canopy, wait, hold on")

    async def test_wait_tail_stop_without_punctuation_still_cancels(self):
        await self.hold_process_command()
        self.stt.canned_text = "Canopy wait stop"
        self.feed(2, SILENCE)
        await self.stopped("voice_stop")
        self.assert_unreserved()

    async def test_wait_tail_hindi_stop_after_receipt_cancels_before_authorization(self):
        await self.hold_process_command()
        self.stt.canned_text = "कैनोपी, एक मिनट, बंद करो।"
        self.feed(2, SILENCE)
        await self.stopped("voice_stop")
        self.assert_unreserved()

    async def test_wait_tail_hinglish_pause_after_receipt_preserves_checkpoint(self):
        await self.check_resumable_wait("Canopy, wait... thoda ruko")

    async def test_wait_tail_continue_cannot_release_followup(self):
        await self.check_resumable_wait("Canopy, wait, continue")

    async def test_recognized_wait_blocks_dispatch_before_mac_pause(self):
        await self.check_native_pause("Canopy, wait")

    async def test_recognized_correction_blocks_dispatch_before_mac_pause(self):
        await self.check_native_pause("Canopy, wait, actually move left")

    async def check_native_pause(self, text):
        await self.start_motion()
        self.stt.canned_text = text
        self.feed(1)
        await self.read("live.stroke")
        self.assertEqual((await self.read("live.stroke")).data["text"], self.stt.canned_text)
        dispatched = await self.finish_first()
        self.submit("task.pause")
        await self.read("task.pausing")
        await self.read("task.paused")
        self.assertIsNone(self.session.desktop.pending)
        self.assertEqual(dispatched, [], "Dispatched after Wait recognition before Mac pause")

    async def test_bare_wait_parks_active_drawing_without_replay(self):
        await self.start_motion()
        self.stt.canned_text = "Wait"
        self.feed(1)
        await self.read("live.stroke")
        await self.read("task.pausing")
        await self.read("task.paused")
        self.assertTrue(self.receipt.cancelled())
        self.submit("action.result", cmd_id="first", ok=True, verified=True, evidence="Late")
        self.submit("live.stop")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.assertIsNone(self.session.desktop.pending)

    async def check_non_controls(self, phrases):
        for seq, text in enumerate(phrases, 1):
            with self.subTest(text=text):
                self.stt.canned_text = text
                self.feed(seq)
                self.assertEqual((await self.read("live.stroke")).data, {"cmd_id": "first", "seq": seq})
                self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
                self.assertFalse(self.receipt.done())
                self.assertTrue(self.session.mic_authorized)

    async def test_ordinary_speech_and_quoted_words_are_not_controls(self):
        await self.start_motion()
        await self.check_non_controls(("I will wait here", '"wait"', '“stop”', "She said रुको",
                                       '“Wait…”', '"Wait?"', "Wait, wait, wait for me"))

    async def test_low_confidence_wait_cannot_control_the_drawing(self):
        from canopy_brain.audio import STTResult

        await self.start_motion()
        for seq, text in enumerate(("Wait", "Canopy, wait"), 1):
            self.stt.transcribe.return_value = STTResult(text, "auto", 0, "fixture", False, 0.1)
            self.feed(seq)
            await self.read("live.stroke")
            self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
            self.assertFalse(self.receipt.done())

    async def test_bare_wait_in_dictation_is_not_pause(self):
        await self.start_motion(dictation=True)
        await self.check_non_controls(("Wait", "Wait.", "wait!", "Wait, wait", "Wait…", "Wait?",
                                       "Wait, wait, wait", "Canopy, wait", "Please wait here",
                                       "Canopy, wait, stop", "Canopy, wait, hold on"))

    async def test_addressed_literals_do_not_reach_stroke_pause_fallback(self):
        await self.start_motion()
        await self.check_non_controls(("Canopy, dictate wait", "Canopy, dictate stop", "Canopy, say “wait”",
                                       "Canopy, dictate Wait?", "Canopy, say “Wait…”"))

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
        for seq, text in enumerate(("Canopy, wait", "कैनोपी, एक मिनट", "Canopy, thoda ruko",
                                    "Canopy, wait a second.", "Canopy, pause the task",
                                    "Canopy, wait, actually move left"), 1):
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

    async def test_recognition_timeout_stops_drawing_and_rejects_late_success(self):
        await self.start_motion()
        self.stt.transcribe.side_effect = TimeoutError()
        self.feed(1)
        await self.read("live.stroke")
        state = await self.stopped("voice_stop")
        self.assertIn("recognition failed", state["message"])
        await self.late_receipt()

    async def test_superseded_hindi_stop_cannot_cancel_new_drawing(self):
        await self.check_superseded_final("कैनोपी, रुको", "draw")

    async def test_cancelled_smaller_returning_after_new_handwriting_cannot_retarget(self):
        await self.check_superseded_final("Canopy, smaller", "handwriting")

    async def check_superseded_final(self, text, operation):
        await self.listen_for_motion()
        await self.begin_task("canvas", ("previous",), operation=operation)
        entered, release, settled = asyncio.Event(), asyncio.Event(), asyncio.Event()
        transcribe = self.stt.transcribe
        self.stt.canned_text = text

        async def delayed(*args, **kwargs):
            asyncio.current_task().add_done_callback(lambda _: settled.set())
            entered.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                await release.wait()
                return await transcribe(*args, **kwargs)

        self.stt.transcribe = delayed
        self.feed(1)
        try:
            self.assertEqual((await self.read("live.stroke")).data["cmd_id"], "previous")
            await asyncio.wait_for(entered.wait(), 1)
            self.submit("action.result", cmd_id="previous", ok=False, verified=False, message="Declined")
            await self.read("task.updated")
            await self.read("budget.update")
            await self.begin_task("canvas", operation=operation)
        finally:
            release.set()
        await asyncio.wait_for(settled.wait(), 1)
        transcribe.assert_awaited_once()
        self.assertTrue(self.socket.sent.empty())
        self.feed(2, SPEECH)
        self.assertEqual((await self.read("live.stroke")).data, {"cmd_id": "first", "seq": 2})
        self.assertFalse(self.receipt.done())
        self.assertTrue(self.session.mic_authorized)

    async def test_repeated_pause_then_stop_never_replays(self):
        await self.start_motion()
        self.feed(1, SPEECH)
        await self.read("live.stroke")
        self.submit("task.pause")
        self.submit("task.pause")
        await self.read("task.pausing")
        await self.read("task.paused")
        self.assertTrue(self.receipt.cancelled())
        self.stt.canned_text = "Stop"
        self.feed(2, SILENCE)
        self.assertEqual((await self.read("live.state")).data["reason"], "voice_stop")
        self.assertFalse(self.server.paused)
        self.assertFalse(self.session.mic_authorized)
        # Parked sockets silently discard receipts. A second Stop is an ordered barrier.
        self.submit("action.result", cmd_id="first", ok=True, verified=True, evidence="Late")
        self.submit("live.stop")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.assertIsNone(self.session.desktop.pending)
        self.assertTrue(self.socket.sent.empty())

    async def test_ordinary_final_releases_next_drawing_once(self):
        await self.check_late_release("I will wait here")

    async def test_addressed_wait_for_me_after_receipt_releases_next_drawing_once(self):
        await self.check_late_release("Canopy, wait for me")

    async def test_hold_on_tight_after_receipt_releases_next_drawing_once(self):
        await self.check_late_release("Canopy, hold on tight")

    async def check_late_release(self, text):
        await self.start_motion()
        self.feed(1, SPEECH)
        await self.read("live.stroke")
        self.assertEqual(await self.finish_first(), [])
        self.stt.transcribe.assert_not_awaited()
        self.stt.canned_text = text
        self.feed(2, SILENCE)
        self.assertEqual((await self.read("action.execute")).data["cmd_id"], "next")
        self.stt.transcribe.assert_awaited_once()
        self.assertTrue(self.socket.sent.empty())

    async def test_addressed_wait_after_receipt_parks_without_replay(self):
        await self.start_motion()
        self.feed(1, SPEECH)
        await self.read("live.stroke")
        self.assertEqual(await self.finish_first(), [])
        self.stt.canned_text = "Canopy, wait"
        self.feed(2, SILENCE)
        await self.read("task.pausing")
        await self.read("task.paused")
        self.assertIsNone(self.session.desktop.pending)
        self.submit("live.stop")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.assertTrue(self.socket.sent.empty())

    async def test_stroke_hold_expiry_parks_and_discards_late_edit(self):
        from canopy_brain import server

        await self.start_motion()
        entered, release, settled = asyncio.Event(), asyncio.Event(), asyncio.Event()
        transcribe = self.stt.transcribe
        self.stt.canned_text = "Canopy, smaller"

        async def delayed(*args, **kwargs):
            asyncio.current_task().add_done_callback(lambda _: settled.set())
            entered.set()
            await release.wait()
            return await transcribe(*args, **kwargs)

        self.stt.transcribe = delayed
        loop = asyncio.get_running_loop()
        # Capture only the stroke deadline. Fire its real callback without a wall-clock wait.
        hold_seconds = server._STROKE_HOLD_SECONDS
        self.assertGreater(hold_seconds, 0)
        deadlines = []
        schedule = loop.call_later

        def capture(delay, callback, *args, **kwargs):
            timer = schedule(delay, callback, *args, **kwargs)
            if delay == hold_seconds:
                deadlines.append((timer, callback, args))
            return timer

        try:
            with patch.object(loop, "call_later", capture):
                self.feed(1)
                await self.read("live.stroke")
                await asyncio.wait_for(entered.wait(), 1)
            self.assertEqual(await self.finish_first(), [])
            self.assertEqual(len(deadlines), 1)
            timer, expire, args = deadlines[0]
            self.assertFalse(timer.cancelled())
            timer.cancel()
            loop.call_soon(expire, *args)
            await self.read("task.pausing")
            await self.read("task.paused")
        finally:
            release.set()
        await asyncio.wait_for(settled.wait(), 1)
        transcribe.assert_awaited_once()
        self.assertIsNone(self.session.desktop.pending)
        self.submit("live.stop")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.assertTrue(self.socket.sent.empty())

    async def hold_process_command(self, text="scroll 0 0 0 -3", *, elements=()):
        """Block the real second command after a verified drawing receipt."""
        await self.listen_for_motion()
        self.journal = self.session.journal = Mock(spec=ActionJournal)
        self.journal.record_intent.return_value = "fixture"
        issue = self.session.permits.issue
        self.now = 1000.0
        self.issue = self.enterContext(patch.object(
            self.session.permits, "issue", side_effect=lambda **kw: issue(now=self.now, **kw)))
        entered = asyncio.Event()
        self.finished = asyncio.Event()
        command = parse_command(text)

        async def followup():
            entered.set()
            self.outcome = await self.session.process_command(command)
            self.finished.set()

        await self.begin_task("canvas", ("first",), followup=followup, elements=elements)
        self.feed(1, SPEECH)
        await self.read("live.stroke")
        self.assertEqual(await self.finish_first(), [])
        # process_command runs through its first suspension before we regain control.
        await asyncio.wait_for(entered.wait(), 1)
        self.assertFalse(self.finished.is_set())
        self.assert_unreserved()
        self.now += 30  # Longer than an ordinary permit, shorter than the stroke hold.

    def assert_unreserved(self):
        self.issue.assert_not_called()
        self.journal.record_intent.assert_not_called()
        self.journal.mark.assert_not_called()
        self.assertIsNone(self.session.pending_effect)
        self.assertIsNone(self.session.desktop.pending)

    async def check_resumable_wait(self, text, *, elements=()):
        await self.hold_process_command(elements=elements)
        self.stt.canned_text = text
        self.feed(2, SILENCE)
        await self.read("task.pausing")
        self.assertEqual((await self.read("task.paused")).data,
                         {"resume_id": self.progress_id, "uncertain": False})
        self.assertIn(self.progress_id, self.server.paused)
        self.assert_unreserved()
        self.assertTrue(self.socket.sent.empty())

    async def test_punctuated_wait_during_active_drawing(self):
        await self.start_motion()
        self.stt.canned_text = "Wait."
        self.feed(1)
        await self.read("live.stroke")
        await self.read("task.pausing")
        await self.read("task.paused")
        self.assertTrue(self.receipt.cancelled())

    async def test_mic_off_keeps_parked_checkpoint_without_resuming(self):
        await self.check_resumable_wait("Canopy, wait")
        self.stt.canned_text = "Mic off"
        self.feed(3)
        state = (await self.read("live.state")).data
        self.assertEqual(state["control"], "mic_off")
        self.assertFalse(self.session.mic_authorized)
        self.assertIn(self.progress_id, self.server.paused)
        self.assert_unreserved()
        self.assertTrue(self.socket.sent.empty())

    async def test_process_command_addressed_wait_preserves_checkpoint(self):
        await self.check_resumable_wait("Canopy, wait")

    async def test_process_command_period_wait_preserves_checkpoint(self):
        await self.check_resumable_wait("Wait.")

    async def test_process_command_exclamation_wait_preserves_checkpoint(self):
        await self.check_resumable_wait("wait!")

    async def test_process_command_repeated_wait_preserves_checkpoint(self):
        await self.check_resumable_wait("Wait, wait")

    async def test_process_command_addressed_wait_a_moment_preserves_checkpoint(self):
        await self.check_resumable_wait("Canopy, wait a moment.")

    async def test_process_command_ellipsis_wait_preserves_checkpoint(self):
        await self.check_resumable_wait("Wait…")

    async def test_process_command_question_wait_preserves_checkpoint(self):
        await self.check_resumable_wait("Wait?")

    async def test_process_command_triple_wait_preserves_checkpoint(self):
        await self.check_resumable_wait("Wait, wait, wait")

    async def test_process_command_stop_does_not_report_an_unsent_keypress(self):
        await self.hold_process_command("press cmd+b")
        self.stt.canned_text = "Stop"
        self.feed(2, SILENCE)
        state = await self.stopped("voice_stop")
        self.assertNotIn("may have reached", state.get("message", ""))
        self.assertNotIn(self.progress_id, self.server.paused)
        self.assert_unreserved()

    async def test_process_command_authorizes_once_after_long_hold(self):
        await self.hold_process_command()
        self.stt.canned_text = "I will wait here"
        self.feed(2, SILENCE)
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "scroll")
        self.issue.assert_called_once()
        self.assertEqual(action["permit"]["issued_at"], self.now)
        self.assertGreater(action["permit"]["expires_at"], self.now)
        self.journal.record_intent.assert_called_once()
        self.assertEqual(self.journal.record_intent.call_args.kwargs["permit_id"], action["permit"]["permit_id"])
        self.journal.mark.assert_called_once_with("fixture", JournalStatus.DISPATCHED)
        self.assertEqual(self.session.pending_effect.command_id, action["cmd_id"])

    async def test_process_command_rechecks_observation_after_long_hold(self):
        await self.hold_process_command()
        revision = self.session.observation_id
        self.session.update_elements([], window_id=42)
        self.assertGreater(self.session.observation_id, revision)
        self.stt.canned_text = "I will wait here"
        self.feed(2, SILENCE)
        await asyncio.wait_for(self.finished.wait(), 1)
        self.assertEqual(self.outcome["status"], "stale")
        self.assert_unreserved()
