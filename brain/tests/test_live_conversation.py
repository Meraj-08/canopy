"""One authenticated recording, independent desktop turns. No device or model."""
import asyncio
import uuid
from unittest.mock import patch

import httpx

if __package__:
    from .test_preliminary_voice import END, PAUSE, SPEECH, LocalScript
    from .test_provider_streaming import Body, DONE, delta
    from .test_voice_route import request
    from .test_voice_session import VoiceSessionFixture
else:
    from test_preliminary_voice import END, PAUSE, SPEECH, LocalScript
    from test_provider_streaming import Body, DONE, delta
    from test_voice_route import request
    from test_voice_session import VoiceSessionFixture
from canopy_brain.audio.stream import VoiceInput
from canopy_brain.protocol import Envelope
from canopy_brain.providers import parse_provider_spec
from canopy_brain.reply_stream import CAPABILITY


class TestLiveConversation(VoiceSessionFixture):
    options = {**VoiceSessionFixture.options,
               "capabilities": ["task.started", "voice.observe", "voice.route.v1", "capture.invalidation"]}
    target = dict(active_app=options["target_app"], scope_id=str(uuid.uuid4()), window_id=9,
                  scan_status="complete", elements=[], mic_authorized=True, screen_authorized=False)

    async def listen(self):
        self.submit("ax.elements", **self.target)
        data = request()
        self.submit("live.start", **data, live_corrections=True)
        self.assertEqual((await self.read("live.state")).data["voice_route"], data["voice_route"])

    async def scroll(self, seq, previous=None):
        self.feed(seq)
        key = (await self.read("ax.query")).data["request_id"]
        if previous:
            self.assertNotEqual(previous, key)
            self.submit("ax.result", request_id=previous, **self.target)
            self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.submit("ax.result", request_id=key, **self.target)
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "scroll")
        self.submit("ax.elements", cmd_id=action["cmd_id"], **self.target)
        self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                    dispatch_certainty="observed_effect", evidence="AX scroll position changed")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], "completed")
        self.assertIsNone(self.session.pending_effect)
        return key, action, task["task_id"]

    async def test_v1_paused_lookup_only_requests_the_final_observation(self):
        recognizer = LocalScript("Canopy, find the total in this window")
        with patch("canopy_brain.server.route.prepare", return_value=recognizer):
            await self.listen()
        self.feed(1, SPEECH + PAUSE)
        # Let the pause recognition and preliminary decision run before the final silence.
        for _ in range(25):
            await asyncio.sleep(0)
        self.assertEqual(recognizer.calls, 1)
        self.assertTrue(self.socket.sent.empty(), "A pre-scan would consume the Mac's turn")
        self.assertFalse(self.session.tasks)
        self.feed(2, END)
        query = await self.read("ax.query")
        self.assertEqual(query.data["purpose"], "voice")
        with patch.object(self.session, "run_task", return_value={
            "task": {"status": "response", "summary": "Local test answer"}
        }) as run:
            self.submit("ax.result", request_id=query.data["request_id"], **self.target)
            await self.read("task.started")
            self.assertEqual((await self.read("task.updated")).data["task"]["status"], "response")
            await self.read("budget.update")
            run.assert_awaited_once()
        self.assertTrue(self.session.mic_authorized)
        self.assertTrue(self.socket.sent.empty())

    async def test_two_requests_one_recording_and_spoken_stop(self):
        await self.listen()
        key, first, task = await self.scroll(1)
        await self.read("budget.update")
        self.stt.canned_text = "Canopy, scroll up"
        _, second, other = await self.scroll(2, key)
        await self.read("budget.update")
        self.assertNotEqual(task, other)
        self.assertNotEqual(first["cmd_id"], second["cmd_id"])
        self.assertNotEqual(first["permit"], second["permit"])
        self.assertTrue(self.session.mic_authorized)
        self.stt.canned_text = "Stop"
        self.feed(3)
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        await self.assert_retired(4)

    async def followup_during_report(self, *, stop=None):
        sending, release, recognized = asyncio.Event(), asyncio.Event(), asyncio.Event()
        send = self.socket.send

        async def delayed(wire):
            if Envelope.from_json(wire).type == "budget.update":
                sending.set()
                await release.wait()
            await send(wire)

        self.socket.send = delayed
        await self.listen()
        try:
            key, _, _ = await self.scroll(1)
            await asyncio.wait_for(sending.wait(), 1)
            transcribe = self.stt.transcribe

            async def next_clip(*args, **kwargs):
                recognized.set()
                return await transcribe(*args, **kwargs)

            with patch.object(self.stt, "transcribe", next_clip):
                if stop == "spoken":
                    self.stt.canned_text = "Stop"
                self.feed(2)
                await asyncio.wait_for(recognized.wait(), 1)
                if stop == "button":
                    self.submit("live.stop")
                if stop:
                    self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        finally:
            release.set()
        return key

    async def test_stop_while_reporting_drops_followup_without_second_outcome(self):
        await self.followup_during_report(stop="button")
        await self.assert_retired(3)
        self.assertEqual(len(self.session.tasks), 1)

    async def test_spoken_stop_preempts_final_budget_send(self):
        await self.followup_during_report(stop="spoken")
        await self.assert_retired(3)
        self.assertEqual(len(self.session.tasks), 1)

    async def test_next_speech_during_final_budget_send_is_not_a_correction(self):
        key = await self.followup_during_report()
        await self.read("budget.update")
        self.assertNotEqual((await self.read("ax.query")).data["request_id"], key)
        self.assertFalse(self.server.paused)

    async def assert_retired(self, seq):
        calls = self.stt.transcribe.await_count
        self.submit("ax.elements", **self.target)
        self.feed(seq)
        self.submit("live.start", **request())
        self.assertEqual((await self.read("error")).data["code"], "inactive")
        self.assertFalse(self.session.mic_authorized)
        self.assertEqual(self.stt.transcribe.await_count, calls)
        self.assertTrue(self.socket.sent.empty())

    async def retire_during_second_chunk(self, *, expire):
        await self.listen()
        await self.scroll(1)
        await self.read("budget.update")
        recognizing, returned = asyncio.Event(), asyncio.Event()
        transcribe = self.stt.transcribe

        async def delayed(*args, **kwargs):
            result = await transcribe(*args, **kwargs)
            recognizing.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                # Simulate a recognizer that still finishes after cancellation.
                returned.set()
                return result

        with patch.object(self.stt, "transcribe", delayed):
            self.feed(2)
            await asyncio.wait_for(recognizing.wait(), 1)
            if expire:
                with patch.object(VoiceInput, "AUDIO_GAP_TIMEOUT", .05):
                    self.feed(3, bytes(640))
                    await asyncio.wait_for(returned.wait(), 1)
            else:
                self.submit("live.stop")
            self.feed(5)
            self.submit("ax.elements", **self.target)
            self.feed(4)
            self.assertEqual((await self.read("live.state")).data["state"], "stopped")
            self.assertTrue(returned.is_set())
        await self.assert_retired(6)
        self.assertEqual(self.stt.transcribe.await_count, 2)
        self.assertEqual(len(self.session.tasks), 1)
        self.assertIsNone(self.session.desktop.pending)

    async def test_stop_during_second_chunk_rejects_late_transcript_and_reordered_pcm(self):
        await self.retire_during_second_chunk(expire=False)

    async def test_expiry_during_second_chunk_rejects_late_transcript_and_reordered_pcm(self):
        await self.retire_during_second_chunk(expire=True)

    async def test_observation_cannot_opt_in_or_undo_revocation(self):
        self.submit("ax.elements", **self.target)
        self.feed(1)
        self.submit("confirm.reply", review_id="none")
        await self.read("error")
        self.assertFalse(self.session.mic_authorized)
        self.stt.transcribe.assert_not_awaited()
        await self.listen()
        await self.scroll(2)
        await self.read("budget.update")
        self.submit("ax.elements", **{**self.target, "mic_authorized": False})
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        await self.assert_retired(3)

    async def test_expiry_after_completion_keeps_mic_closed(self):
        await self.listen()
        await self.scroll(1)
        await self.read("budget.update")
        with patch.object(VoiceInput, "AUDIO_GAP_TIMEOUT", .05):
            self.feed(2, bytes(640))  # Silence between requests.
            self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        await self.assert_retired(3)

    async def test_revocation_while_preparing_cannot_be_undone_by_late_ready(self):
        loading = asyncio.Event()

        async def late_load(model):
            loading.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                return self.stt

        with patch("canopy_brain.server.route.prepare", late_load):
            self.submit("live.start", **request(), live_corrections=True)
            await asyncio.wait_for(loading.wait(), 1)
            self.submit("ax.elements", **{**self.target, "mic_authorized": False})
            self.assertEqual((await self.read("live.state")).data["state"], "stopped")
            await self.assert_retired(1)

    async def test_second_dictation_needs_new_approval(self):
        editor = dict(ref=3, role="AXTextArea", label="Draft", focused=True, enabled=True,
                      secure=False, frame=[0, 0, 800, 500])
        snapshot = {**self.target, "elements": [editor]}
        approval = dict(approved=True, target_app=snapshot["active_app"],
                        elements=[editor], window_id=snapshot["window_id"])

        async def review(seq):
            self.feed(seq)
            query = await self.read("ax.query")
            self.submit("ax.result", request_id=query.data["request_id"], **snapshot)
            await self.read("task.started")
            return (await self.read("confirm.request")).data["review_id"]

        await self.listen()
        self.stt.canned_text = "Canopy, dictate Trip notes"
        first = await review(1)
        self.submit("confirm.reply", review_id=first, **approval)
        cmd = (await self.read("action.execute")).data["cmd_id"]
        self.submit("ax.elements", cmd_id=cmd, **snapshot)
        self.submit("action.result", cmd_id=cmd, ok=True, verified=True, partial_change=False,
                    dispatch_certainty="observed_effect", evidence="AX selection replacement matched")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")
        await self.read("budget.update")
        self.stt.canned_text = "Canopy, dictate Revised notes"
        second = await review(2)
        self.assertNotEqual(first, second)
        self.submit("confirm.reply", review_id=first, **approval)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_review")
        self.submit("live.stop")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        self.submit("confirm.reply", review_id=second, **approval)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_review")
        self.assertIsNone(self.session.desktop.pending)

    async def test_parked_correction_does_not_ignore_mic_revocation(self):
        await self.listen()
        self.feed(1)
        await self.read("ax.query")
        self.stt.canned_text = "Canopy, actually use Friday"
        self.feed(2)
        await self.read("task.pausing")
        await self.read("task.paused")
        await self.read("live.correction")
        self.submit("ax.elements", **{**self.target, "mic_authorized": False})
        self.assertEqual((await self.read("live.state")).data["state"], "stopped")
        # The paused socket ignores ordinary commands. Dismiss is the barrier.
        self.submit("live.start", **request())
        self.feed(3)
        self.submit("task.dismiss")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.assertFalse(self.session.mic_authorized)
        self.assertEqual(self.stt.transcribe.await_count, 2)

    async def test_next_request_still_needs_wake_word_and_same_window(self):
        await self.listen()
        await self.scroll(1)
        await self.read("budget.update")
        self.stt.canned_text = "Scroll up"
        self.feed(2)
        self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
        self.stt.canned_text = "Canopy, scroll up"
        self.feed(3)
        key = (await self.read("ax.query")).data["request_id"]
        self.submit("ax.result", request_id=key, **{**self.target, "window_id": 10})
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
        self.assertEqual(len(self.session.tasks), 1)
        self.assertIsNone(self.session.desktop.pending)


class TestLiveVoiceBudget(VoiceSessionFixture):
    options = {**TestLiveConversation.options, "mode": "guide", "drive_consent": False,
               "capabilities": [*TestLiveConversation.options["capabilities"], "budget.reserve.v1", CAPABILITY]}

    async def test_guide_questions_require_a_fresh_address_and_observation(self):
        adapter = self.session.router.adapters[0]
        adapter.spec = parse_provider_spec("ollama:fixture")
        self.submit("ax.elements", **TestLiveConversation.target)
        self.submit("live.start", **request(), live_corrections=True)
        await self.read("live.state")
        queries = set()
        for seq, question in [(1, "How long is this hike?"), (3, "What about the return route?")]:
            self.stt.canned_text = question
            self.feed(seq)
            self.assertEqual((await self.read("error")).data["code"], "voice_feedback")
            body = Body(delta('answer "About one hour."'), DONE)
            adapter.transport = httpx.MockTransport(lambda _: httpx.Response(200, stream=body))
            self.stt.canned_text = "Canopy, " + question
            self.feed(seq + 1)
            key = (await self.read("ax.query")).data["request_id"]
            self.assertNotIn(key, queries)
            queries.add(key)
            self.submit("ax.result", request_id=key, **TestLiveConversation.target)
            await self.read("task.started")
            task = (await self.read("task.updated")).data["task"]
            self.assertEqual((task["status"], task["summary"]), ("preview", "About one hour."))
            await self.read("budget.update")
            self.assertTrue(self.session.mic_authorized)

    async def test_two_streamed_guide_replies_use_fresh_voice_ids(self):
        adapter = self.session.router.adapters[0]
        adapter.spec = parse_provider_spec("ollama:fixture")
        self.submit("ax.elements", **TestLiveConversation.target)
        self.submit("live.start", **request(), live_corrections=True)
        await self.read("live.state")
        queries = set()
        for seq, title in enumerate(("First", "Second"), 1):
            body = Body(delta(f'answer "{title} title'), delta('."'), DONE)
            adapter.transport = httpx.MockTransport(lambda _: httpx.Response(200, stream=body))
            self.stt.canned_text = "Canopy, find the title in this window"
            self.feed(seq)
            query = (await self.read("ax.query")).data["request_id"]
            self.assertNotIn(query, queries)
            queries.add(query)
            self.submit("ax.result", request_id=query, **TestLiveConversation.target)
            await self.read("task.started")
            partial = await self.read("assistant.partial")
            self.assertEqual(partial.data, {"id": str(uuid.UUID(query)), "seq": 1, "text": title})
            task = (await self.read("task.updated")).data["task"]
            self.assertEqual((task["status"], task["summary"]), ("preview", title + " title."))
            await self.read("budget.update")
            self.assertIsNone(self.session.reply_stream)
            self.assertTrue(self.session.mic_authorized)

    async def paid_result(self, *, malformed):
        budget = self.session.budget

        async def plan(**kwargs):
            # Exercise the real reservation handshake and parser without a provider.
            charge = await budget.reserve_recorded("openai", 1000, 500, model="gpt-6.2-sol", role="planner")
            if malformed:
                budget.settle(charge, 100, 10)
                return "ollama:fixture", ["move invalid"], 1.0
            budget.mark_usage_unknown(charge)
            return "ollama:fixture", ['say "Test answer"'], 1.0

        self.session.router.stream_plan = plan
        self.submit("ax.elements", **TestLiveConversation.target)
        self.submit("live.start", **request(), live_corrections=True)
        await self.read("live.state")
        self.stt.canned_text = "Canopy, find the total in this window"
        self.feed(1)
        key = (await self.read("ax.query")).data["request_id"]
        self.submit("ax.result", request_id=key, **TestLiveConversation.target)
        await self.read("task.started")
        reservation = (await self.read("budget.reserve")).data
        self.submit("budget.recorded", request_id=reservation["request_id"])
        report = (await self.read("budget.update")).data
        outcome = (await self.read("task.updated")).data
        return reservation, report, outcome

    async def paid_lookup(self, *, malformed):
        reservation, report, outcome = await self.paid_result(malformed=malformed)
        if report["remaining_usd"] == 0:
            terminal = report.pop("terminal_task")
            self.assertEqual(terminal, {
                "status": outcome["task"]["status"], "summary": outcome["task"]["summary"],
                "provider": outcome["provider"], "route": outcome["route"],
            })
        self.assertEqual(outcome["budget"], report)
        return reservation["committed_usd"], report, outcome["task"]["status"]

    def set_exact_cap(self):
        budget = self.session.budget
        estimate = type(budget)(max_usd=1).reserve("openai", 1000, 500, model="gpt-6.2-sol")
        budget.max_usd = estimate.reserved_usd

    async def test_exact_cap_withholds_reply_invalidated_before_publication(self):
        self.set_exact_cap()
        run = self.session.run_task

        async def invalidate(*args, **kwargs):
            outcome = await run(*args, **kwargs)
            self.assertEqual(outcome["task"]["summary"], "Test answer")
            self.session.invalidate_observation()
            return outcome

        with patch.object(self.session, "run_task", invalidate):
            _, report, outcome = await self.paid_result(malformed=False)
        self.assertEqual(report["terminal_task"]["status"], "stale")
        self.assertEqual(outcome["task"]["status"], "stale")
        self.assertNotIn("Test answer", str((report, outcome)))

    async def test_exact_cap_rechecks_reply_after_suspended_budget_send(self):
        self.set_exact_cap()
        send = self.socket.send

        async def invalidate(wire):
            await send(wire)
            if Envelope.from_json(wire).type == "budget.update":
                # Change the evidence without cancelling the worker via a voice Stop.
                await asyncio.sleep(0)
                self.session.invalidate_observation()

        self.socket.send = invalidate
        _, report, outcome = await self.paid_result(malformed=False)
        self.assertEqual(report["terminal_task"]["summary"], "Test answer")
        self.assertEqual(outcome["task"]["status"], "stale")
        self.assertNotIn("Test answer", str(outcome))

    async def test_exact_cap_includes_guide_preview_with_unknown_charge(self):
        self.set_exact_cap()
        committed, report, status = await self.paid_lookup(malformed=False)
        self.assertEqual(status, "preview")
        self.assertEqual(report["remaining_usd"], 0)
        self.assertAlmostEqual(report["reserved_usd"], committed)
        self.assertEqual(report["unknown_usage_reservations"], 1)

    async def test_settled_charge_precedes_parse_error_teardown(self):
        committed, report, status = await self.paid_lookup(malformed=True)
        self.assertEqual(status, "parse_error")
        self.assertGreater(report["spent_usd"], 0)
        self.assertLess(report["spent_usd"], committed)
        self.assertEqual(report["reserved_usd"], 0)
        self.submit("live.stop")
        await self.read("live.state")
        self.assertFalse(self.session.mic_authorized)

    async def test_unknown_charge_survives_unpaid_followup_without_reordering_it(self):
        committed, report, status = await self.paid_lookup(malformed=False)
        self.assertEqual(status, "preview")
        self.assertAlmostEqual(report["reserved_usd"], committed)
        self.stt.canned_text = "Canopy, scroll down"
        self.feed(2)
        key = (await self.read("ax.query")).data["request_id"]
        self.submit("ax.result", request_id=key, **TestLiveConversation.target)
        await self.read("task.started")
        await self.read("task.updated")
        followup = (await self.read("budget.update")).data
        self.assertAlmostEqual(followup["reserved_usd"], committed)
