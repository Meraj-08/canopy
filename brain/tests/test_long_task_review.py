"""Safety regressions for long-task checkpoints. All native and planner calls are fixtures."""
import asyncio
from unittest.mock import AsyncMock

if __package__:
    from .test_general_act import GeneralActFixture, ReviewFixture, button, refused, sent, verified
else:
    from test_general_act import GeneralActFixture, ReviewFixture, button, refused, sent, verified

from canopy_brain.protocol import make_owner_proof
from canopy_brain.providers import BudgetExceededError
from canopy_brain.goal_check import advance_step, task_steps


class LongTaskReview(GeneralActFixture):
    def test_blank_document_does_not_prove_requested_contents(self):
        steps = task_steps('Create a new TextEdit document containing "Friday"')
        self.assertEqual(len(steps), 1)
        row = dict(action="new_document", before="com.apple.TextEdit", after="com.apple.TextEdit",
                   document_id="draft-1", evidence_source="ax_readback", readback_matched=True,
                   evidence="AX verified a new focused blank unsaved TextEdit document")
        advance_step(steps, row, 0)
        self.assertFalse(steps[0]["done"], steps)

    async def test_once_only_press_with_unrelated_change(self):
        self.s.update_elements([button(1, "Next"), button(2, "Time 10:01", "AXStaticText")])
        await self.run_goal(["ax_press #1", "ax_press #1", 'done "ok"'],
                            [(sent(), [button(1, "Next"), button(2, "Time 10:02", "AXStaticText")]),
                             (sent(changed=False), [button(1, "Next")])],
                            "Press Next exactly once and check the page title")
        self.assertEqual([c["kind"] for c in self.commands], ["ax_press"])

    async def test_unrelated_verified_tabs_do_not_advance_the_goal(self):
        def controls(i):
            return [button(i, f"Unrelated {i}", "AXTab")]
        self.s.update_elements(controls(1))
        plans = [f"ax_press #{i}" for i in range(1, 13)] + ['say "Check the draft"']
        outcomes = [(verified("AX tab selected"), controls(i + 1)) for i in range(1, 13)]
        task = await self.run_goal(plans, outcomes, 'Press "Preview" then type "Thursday"')
        self.assertFalse(any(step["done"] for step in task["steps"]))
        self.assertEqual(len(self.commands), 10)

    async def pause_after_first_step(self, *, exhausted=None, edit=False):
        notes = "com.apple.Notes"
        self.s.active_app = notes
        self.s.scope_id = "old"
        controls = [button(8, "Draft", "AXTextField", focused=True)] if edit else []
        self.s.update_elements(controls, window_id=42)
        evidence = "AX selection replacement matched" if edit else "AX window frame matched"
        self.outcomes = [(verified(evidence), controls, notes, 42)]
        waiting = asyncio.Event()

        async def plan(**kw):
            if self.commands:
                waiting.set()
                await asyncio.Future()
            return "local:fixture", ['type "Prefix"' if edit else 'move_window "Notes" left'], 1

        self.s.router.stream_plan = plan
        first = 'first type "Prefix"' if edit else "move Notes left"
        worker = asyncio.create_task(self.s.run_task(first + ' then type "Thursday"'))
        try:
            await asyncio.wait_for(waiting.wait(), 1)
            task = next(iter(self.s.tasks.values()))
            if not edit:
                self.assertTrue(task.resumable)
                self.assertEqual([s["done"] for s in task.steps], [True, False])
        finally:
            self.s.stop_all()
            worker.cancel()
            await asyncio.gather(worker, return_exceptions=True)
        if exhausted == "usd":
            self.s.budget.spent_usd = self.s.budget.max_usd
        if exhausted == "tokens":
            self.s.budget.input_tokens = self.s.budget.max_tokens
            with self.assertRaises(BudgetExceededError):
                self.s.budget.check_before_call()
        saved = self.s.checkpoint(task)
        self.setUp()
        self.s.active_app = notes
        self.s.scope_id = "new"
        self.s.scan_status = "complete"
        self.s.update_elements(controls, window_id=42)
        return task, saved

    async def test_correction_does_not_retype_verified_prefix(self):
        task, saved = await self.pause_after_first_step(edit=True)
        if not task.resumable:
            self.assertEqual((await self.s.resume_task(saved, "actually, use Friday"))["task"]["status"], "blocked")
            return
        self.assertEqual([s["done"] for s in task.steps], [True, False])
        controls = list(self.s.elements.values())
        self.outcomes = [(verified("Inspected"), controls, self.s.active_app, 42),
                         (verified("AX selection replacement matched"), controls, self.s.active_app, 42)]
        self.s.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ['type "Prefix"'], 1),
            ("local:fixture", ['say "Check the draft"'], 1)])
        await self.s.resume_task(saved, "actually, use Friday")
        self.assertNotIn("type", [c["kind"] for c in self.commands])

    async def test_resumed_task_still_asks_after_a_hostile_screen(self):
        for hostile in (False, True):
            with self.subTest(hostile=hostile):
                self.setUp()
                task, saved = await self.pause_after_first_step()
                task.saw_directives = hostile
                control = button(9, "Continue")
                self.outcomes = [(verified("Inspected"), [control], self.s.active_app, 42), (refused(), None)]
                self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ["ax_press #9"], 1))
                await self.s.resume_task(saved, "resume")
                self.assertEqual([(c["kind"], c["args"].get("review")) for c in self.commands][-1],
                                 ("ax_press", "required" if hostile else None))

    async def test_inspection_must_still_match_the_checkpoint(self):
        _, saved = await self.pause_after_first_step()
        self.outcomes = [(verified("Inspected"), [], self.s.active_app, 43)]
        self.s.router.stream_plan = AsyncMock()
        result = await self.s.resume_task(saved, "resume")
        self.assertEqual(result["task"]["status"], "blocked")
        self.s.router.stream_plan.assert_not_awaited()
        self.assertEqual([c["kind"] for c in self.commands], ["inspect"])

    async def test_resume_preserves_attempt_and_time_limits(self):
        task, saved = await self.pause_after_first_step()
        for attempts, seconds in [(128, 0), (1, 1200)]:
            task.attempts, task.active_seconds = attempts, seconds
            result = await self.s.resume_task(saved, "resume")
            self.assertEqual(result["task"]["status"], "blocked")
            self.assertFalse(self.commands)

    async def test_resume_preserves_exhausted_dollar_budget(self):
        _, saved = await self.pause_after_first_step(exhausted="usd")
        self.outcomes = [(verified("Inspected"), [], self.s.active_app, 42)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check the draft"'], 1))
        await self.s.resume_task(saved, "resume")
        with self.assertRaises(BudgetExceededError):
            self.s.budget.check_before_call()

    async def test_private_resume_never_reactivates_task(self):
        task, saved = await self.pause_after_first_step()
        self.s.router.stream_plan = AsyncMock()
        self.s.on_progress = AsyncMock()
        original = task.text, task.resume_id, task.status
        for grant in (None, saved):
            self.assertEqual(await self.s.resume_task(grant, "Actually, use OTP 123456"),
                             self.s.private_request_stop())
        self.assertEqual((task.text, task.resume_id, task.status), original)
        task.text = "type PIN 4821"
        self.assertEqual(await self.s.resume_task(saved, "Resume"), self.s.private_request_stop())
        task.text = original[0]
        task.steps[0]["request"] = "type PIN 4821"
        self.assertEqual(await self.s.resume_task(saved, "Resume"), self.s.private_request_stop())
        # Harmless in isolation, sensitive after the completed step is prepended.
        task.steps[0]["request"] = "type PIN"
        self.assertEqual(await self.s.resume_task(saved, "Actually, 4821"), self.s.private_request_stop())
        self.assertEqual((task.text, task.resume_id, task.status), original)
        self.assertFalse(self.s.tasks or self.commands)
        self.s.router.stream_plan.assert_not_called()
        self.s.on_progress.assert_not_called()

    async def test_resume_preserves_exhausted_token_budget(self):
        _, saved = await self.pause_after_first_step(exhausted="tokens")
        self.outcomes = [(verified("Inspected"), [], self.s.active_app, 42)]
        self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check the draft"'], 1))
        await self.s.resume_task(saved, "resume")
        with self.assertRaises(BudgetExceededError):
            self.s.budget.check_before_call()

    async def test_correcting_remaining_text_does_not_replay_verified_move(self):
        task, saved = await self.pause_after_first_step()
        notes = self.s.active_app
        self.outcomes = [(verified("Inspected"), [], notes, 42),
                         (verified("AX window frame matched"), [], notes, 42)]
        self.s.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ['move_window "Notes" left'], 1),
            ("local:fixture", ['say "Check the draft"'], 1)])
        await self.s.resume_task(saved, "actually, use Friday")
        self.assertIn("Friday", task.text)
        self.assertEqual([c["kind"] for c in self.commands], ["inspect"])


class DismissalReview(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, confirmations=True, revoked_tasks=[],
                   capabilities=["task.started", "capture.invalidation", "act.general.v1", "task.progress"])

    async def test_explicit_dismissal_revokes_checkpoint(self):
        target = dict(active_app="com.apple.TextEdit", elements=[self.field], window_id=41,
                      scope_id="11111111-1111-1111-1111-111111111111", scan_status="complete")
        self.post("ax.elements", **target)

        async def pending(**kw):
            await asyncio.Future()

        self.session.router.stream_plan = pending
        self.post("input.text.append", text="Prepare a draft and check the date")
        await self.read("task.started")
        token = (await self.read("task.progress")).data["id"]
        self.post("task.dismiss")
        await self.status("stopped")
        self.assertNotIn(token, self.server.paused)
        self.assertFalse(next(iter(self.session.tasks.values())).resumable)
        await self.close()
        self.assertNotIn(token, self.server.paused)

        self.sid = None
        self.handle = asyncio.create_task(self.server.handle_connection(self))
        self.post("session.create", owner_nonce="next", owner_proof=make_owner_proof(self.owner_token, "next"),
                  **self.options)
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]
        self.session.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check the app"'], 1))
        target["scope_id"] = "22222222-2222-2222-2222-222222222222"
        self.post("ax.elements", **target)
        self.post("task.resume", resume_id=token, text="resume")
        await self.read("task.started")
        reply = await asyncio.wait_for(self.outgoing.get(), 1)
        self.assertEqual(reply.type, "task.updated", reply.data.get("kind"))
        self.assertEqual(reply.data["task"]["status"], "blocked")

    async def reconnect(self, nonce):
        await self.close()
        self.sid = None
        self.handle = asyncio.create_task(self.server.handle_connection(self))
        self.post("session.create", owner_nonce=nonce, owner_proof=make_owner_proof(self.owner_token, nonce),
                  **self.options)
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]

    def observe_target(self):
        self.target = dict(active_app="com.apple.TextEdit", elements=[self.field], window_id=41,
                           scope_id="11111111-1111-1111-1111-111111111111", scan_status="complete")
        self.post("ax.elements", **self.target)

    async def pause_and_reconnect(self):
        self.observe_target()

        async def pending(**kw):
            await asyncio.Future()

        self.session.router.stream_plan = pending
        self.post("input.text.append", text="Prepare a draft and check the date")
        await self.read("task.started")
        token = (await self.read("task.progress")).data["id"]
        await self.reconnect("second")
        self.assertIn(token, self.server.paused)
        return token

    async def assert_resume_blocked(self, token, confirmed=False):
        self.session.router.stream_plan = AsyncMock()
        self.target["scope_id"] = "22222222-2222-2222-2222-222222222222"
        self.post("ax.elements", **self.target)
        self.post("task.resume", resume_id=token, text="resume", confirmed=confirmed)
        await self.read("task.started")
        await self.status("blocked")  # No action.execute, even for inspection.
        self.session.router.stream_plan.assert_not_awaited()

    async def pending_second_edit(self, *, pause_with_result=False):
        self.observe_target()
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ['type "Prefix"'], 1),
            ("local:fixture", ['type "Friday"'], 1),
        ])
        self.post("input.text.append", text='first type "Prefix" then type "Friday"')
        await self.read("task.started")
        token = (await self.read("task.progress")).data["id"]
        first = (await self.read("action.execute")).data
        self.post("ax.elements", **self.target, cmd_id=first["cmd_id"])
        self.post("action.result", cmd_id=first["cmd_id"], **verified("AX selection replacement matched"))
        if pause_with_result:
            self.post("task.pause")
            events = [await asyncio.wait_for(self.outgoing.get(), 0.5) for _ in range(2)]
            self.assertCountEqual([e.type for e in events], ["task.pausing", "task.progress"])
            progress = next(e for e in events if e.type == "task.progress")
        else:
            progress = await self.read("task.progress")
        self.assertEqual([s["done"] for s in progress.data["steps"]], [True, False])
        if pause_with_result:
            return token, None
        second = (await self.read("action.execute")).data
        start = asyncio.get_running_loop().time()
        self.post("task.pause")
        await self.read("task.pausing")
        self.assertLess(asyncio.get_running_loop().time() - start, 0.5)
        return token, second["cmd_id"]

    async def resume_second_edit(self, proposal):
        token, command = await self.pending_second_edit()
        self.post("task.unsent", cmd_id=command)
        self.assertEqual((await self.read("task.paused")).data, {"resume_id": token, "uncertain": False})
        self.post("action.result", cmd_id=command, **verified("Late result"))
        await self.reconnect("revised")
        self.target["scope_id"] = "22222222-2222-2222-2222-222222222222"
        self.post("ax.elements", **self.target)
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", [proposal], 1),
            ("local:fixture", ['say "Check the draft"'], 1),
        ])
        self.post("task.resume", resume_id=token, text="resume", correction="Actually, use Saturday")
        await self.read("task.started")
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        self.post("ax.elements", **self.target, cmd_id=inspect["cmd_id"])
        self.post("action.result", cmd_id=inspect["cmd_id"], **verified("Inspected"))
        progress = (await self.read("task.progress")).data
        self.assertNotEqual(progress["id"], token)
        self.assertEqual([(s["request"], s["done"]) for s in progress["steps"]],
                         [('type "Prefix"', True), ('type "Saturday"', False)])

    async def test_correction_after_verified_edit_resumes_only_unsent_suffix(self):
        await self.resume_second_edit('type "Saturday"')
        edit = (await self.read("action.execute")).data
        self.assertEqual((edit["kind"], edit["args"]["text"]), ("type", "Saturday"))
        self.post("ax.elements", **self.target, cmd_id=edit["cmd_id"])
        self.post("action.result", cmd_id=edit["cmd_id"], **verified("AX selection replacement matched"))
        progress = (await self.read("task.progress")).data
        self.assertEqual([s["done"] for s in progress["steps"]], [True, True])
        await self.read("task.updated")

    async def test_second_redirect_only_replans_unsent_work_with_new_review(self):
        original = self.session
        await self.resume_second_edit('type "Saturday"')
        previous = next(iter(original.tasks.values()))
        current = self.session.tasks[previous.task_id]
        self.assertNotEqual(previous.resume_id, current.resume_id)
        self.assertEqual(previous.text, 'first type "Prefix" then type "Friday"')
        stale = (await self.read("action.execute")).data
        self.assertEqual(stale["args"]["review"], "required")
        self.post("task.pause")
        await self.read("task.pausing")
        self.post("task.unsent", cmd_id=stale["cmd_id"])
        token = (await self.read("task.paused")).data["resume_id"]
        self.assertIsNotNone(token)
        await self.reconnect("third")
        self.target["scope_id"] = "33333333-3333-3333-3333-333333333333"
        self.post("ax.elements", **self.target)
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ['type "Sunday"'], 1),
            ("local:fixture", ['ax_set #1 "Prefix"'], 1),
        ])
        self.post("task.resume", resume_id=token, text="resume", correction="Instead, use Sunday",
                  spoken_takeover=True, confirmed=False)
        await self.read("task.started")
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        self.post("ax.elements", **self.target, cmd_id=inspect["cmd_id"])
        self.post("action.result", cmd_id=inspect["cmd_id"], **verified("Inspected"))
        progress = (await self.read("task.progress")).data
        self.assertNotEqual(progress["id"], token)
        self.assertEqual([(s["request"], s["done"]) for s in progress["steps"]],
                         [('type "Prefix"', True), ('type "Sunday"', False)])
        edit = (await self.read("action.execute")).data
        latest = self.session.tasks[previous.task_id]
        self.assertEqual(latest.text, 'first type "Prefix" then type "Sunday"')
        self.assertEqual(current.text, 'first type "Prefix" then type "Saturday"')
        self.post("action.result", cmd_id=stale["cmd_id"], **verified("AX selection replacement matched"))
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.assertEqual([s["done"] for s in latest.steps], [True, False])
        self.assertEqual(edit["args"], {"text": "Sunday", "review": "required"})
        self.assertNotEqual(edit["permit"]["session_id"], stale["permit"]["session_id"])
        self.post("ax.elements", **self.target, cmd_id=edit["cmd_id"])
        self.post("action.result", cmd_id=edit["cmd_id"], **verified("AX selection replacement matched"))
        await self.read("task.progress")
        self.assertIn("already verified", (await self.read("task.updated")).data["task"]["summary"])
        self.assertEqual((len(current.verified_prefix), len(latest.verified_prefix)), (1, 2))
        self.assertNotIn(token, self.server.paused)

    async def test_revised_plan_cannot_repeat_verified_edit_with_another_verb(self):
        await self.resume_second_edit('ax_set #1 "Prefix"')
        outcome = (await self.read("task.updated")).data["task"]
        self.assertIn("already verified", outcome["summary"])

    async def test_pause_queued_with_verified_result_keeps_progress_before_next_dispatch(self):
        token, _ = await self.pending_second_edit(pause_with_result=True)
        self.assertEqual((await self.read("task.paused")).data, {"resume_id": token, "uncertain": False})
        self.assertEqual(len(self.server.paused[token][1][0].verified_inputs), 1)
        self.assertEqual(self.session.router.stream_plan.await_count, 1)

    async def test_stop_preempts_native_reconciliation(self):
        token, command = await self.pending_second_edit()
        start = asyncio.get_running_loop().time()
        self.post("task.dismiss")
        await self.status("stopped")
        self.assertLess(asyncio.get_running_loop().time() - start, 0.1)
        self.post("task.unsent", cmd_id=command)
        await self.close()
        self.assertNotIn(token, self.server.paused)

    async def test_partial_or_stale_completion_cannot_release_write(self):
        token, command = await self.pending_second_edit()
        self.post("task.unsent", cmd_id="stale")
        self.post("task.unsent", cmd_id=command, partial_change=True)
        self.post("action.result", cmd_id=command, **verified("Stale completion"))
        self.assertEqual((await self.read("task.paused")).data, {"resume_id": None, "uncertain": True})
        self.post("task.unsent", cmd_id=command)
        await self.close()
        self.assertNotIn(token, self.server.paused)
        self.assertIsNotNone(self.session.pending_effect)

    async def test_spoken_resume_replaces_entire_directional_date(self):
        token, _ = await self.pending_second_edit(pause_with_result=True)
        task_id = next(iter(self.session.tasks))

        async def pending(**kw):
            await asyncio.Future()

        for index, (cue, expected) in enumerate((
            ("nahi, aane wale parso ka", "Day after tomorrow"),
            ("nahi, beete parso wala", "Day before yesterday"),
            ("actually, use Friday", "Friday"),
        ), start=2):
            if index > 2:
                self.post("task.pause")
                await self.read("task.pausing")
            self.assertEqual((await self.read("task.paused")).data["resume_id"], token)
            await self.reconnect(f"date-{index}")
            self.session.router.stream_plan = pending
            self.target["scope_id"] = f"{index:08d}-1111-1111-1111-111111111111"
            self.post("ax.elements", **self.target)
            self.post("task.resume", resume_id=token, text="resume", correction=cue,
                      spoken_takeover=True, confirmed=False)
            await self.read("task.started")
            inspect = (await self.read("action.execute")).data
            self.assertEqual(inspect["kind"], "inspect")
            self.post("ax.elements", **self.target, cmd_id=inspect["cmd_id"])
            self.post("action.result", cmd_id=inspect["cmd_id"], **verified("Inspected"))
            progress = (await self.read("task.progress")).data
            self.assertNotEqual(progress["id"], token)
            token = progress["id"]
            self.assertEqual(self.session.tasks[task_id].text, f'first type "Prefix" then type "{expected}"')
            self.assertEqual([(s["request"], s["done"]) for s in progress["steps"]],
                             [('type "Prefix"', True), (f'type "{expected}"', False)])

    async def test_live_pause_resumes_revised_goal_on_fresh_socket(self):
        self.observe_target()

        async def pending(**kw):
            await asyncio.Future()

        self.session.router.stream_plan = pending
        self.post("input.text.append", text="Prepare a draft for Friday")
        await self.read("task.started")
        token = (await self.read("task.progress")).data["id"]
        self.post("task.pause")
        await self.read("task.pausing")
        self.assertEqual((await self.read("task.paused")).data, {"resume_id": token, "uncertain": False})

        await self.reconnect("corrected")
        self.target["scope_id"] = "22222222-2222-2222-2222-222222222222"
        self.post("ax.elements", **self.target)
        planned = AsyncMock(return_value=("local:fixture", ['say "Check the draft"'], 1))
        self.session.router.stream_plan = planned
        self.post("task.resume", resume_id=token, text="resume", correction="Actually, use Saturday")
        await self.read("task.started")
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        self.post("ax.elements", **self.target, cmd_id=inspect["cmd_id"])
        self.post("action.result", cmd_id=inspect["cmd_id"], ok=True, verified=True, evidence="Fresh target")
        progress = await self.read("task.progress")
        self.assertNotEqual(progress.data["id"], token)
        self.assertIn("Saturday", progress.data["steps"][0]["request"])
        await self.read("task.updated")
        self.assertTrue(planned.await_count)
        self.assertNotIn(token, self.server.paused)

    async def test_dismiss_paused(self):
        token = await self.pause_and_reconnect()
        self.post("task.dismiss", resume_id=token)
        await self.status("stopped")
        await self.reconnect("third")
        await self.assert_resume_blocked(token)

    async def test_stop_paused(self):
        token = await self.pause_and_reconnect()
        self.post("live.stop", resume_id=token)
        await self.read("live.state")
        await self.reconnect("third")
        await self.assert_resume_blocked(token)

    async def test_expired_before_timer_callback(self):
        from unittest.mock import patch
        token = await self.pause_and_reconnect()
        expiry, _ = self.server.paused[token]
        loop = asyncio.get_running_loop()
        self.assertLessEqual(expiry.when() - loop.time(), 1800)
        with patch.object(loop, "time", return_value=expiry.when()):
            self.assertIsNone(self.server._take_checkpoint(token))
        await self.assert_resume_blocked(token)

    async def test_dismiss_while_disconnect_is_cancelling(self):
        await self.race_disconnect(offline_stop=False)

    async def test_offline_stop_while_disconnect_is_cancelling(self):
        await self.race_disconnect(offline_stop=True)

    async def race_disconnect(self, offline_stop):
        self.observe_target()
        cancelling, release = asyncio.Event(), asyncio.Event()

        async def pending(**kw):
            try:
                await asyncio.Future()
            finally:
                cancelling.set()
                await release.wait()

        self.session.router.stream_plan = pending
        self.post("input.text.append", text="Prepare a draft and check the date")
        await self.read("task.started")
        token = (await self.read("task.progress")).data["id"]
        original = self.handle
        self.incoming.put_nowait(None)
        try:
            await asyncio.wait_for(cancelling.wait(), 2)
            self.sid = None
            self.handle = asyncio.create_task(self.server.handle_connection(self))
            options = dict(self.options, revoked_tasks=[token]) if offline_stop else self.options
            self.post("session.create", owner_nonce="second",
                      owner_proof=make_owner_proof(self.owner_token, "second"), **options)
            self.sid = (await self.read("session.created")).session
            self.session = self.server.sessions[self.sid]
            if not offline_stop:
                self.post("task.dismiss", resume_id=token)
                await self.status("stopped")
        finally:
            release.set()
            await asyncio.wait_for(original, 2)
        self.assertNotIn(token, self.server.paused)
        if offline_stop:
            await self.assert_resume_blocked(token, confirmed=True)

    def age_pause(self, token, seconds):
        from unittest.mock import Mock
        expiry, saved = self.server.paused[token]
        expiry.cancel()
        timer = Mock()
        timer.when.return_value = expiry.when() - seconds
        self.server.paused[token] = timer, saved

    async def test_sensitive_correction_consumes_fresh_grant_without_start(self):
        await self.check_sensitive_correction(0)

    async def test_sensitive_correction_consumes_unconfirmed_grant_without_start(self):
        await self.check_sensitive_correction(600)

    async def check_sensitive_correction(self, age):
        token = await self.pause_and_reconnect()
        if age:
            self.age_pause(token, age)
        self.session.router.stream_plan = AsyncMock()
        self.post("task.resume", resume_id=token, text="resume", correction="Actually, use OTP 123456")
        self.assertEqual((await self.read("task.updated")).data, self.session.private_request_stop())
        self.assertNotIn(token, self.server.paused)
        self.session.router.stream_plan.assert_not_called()
        await self.assert_resume_blocked(token, confirmed=True)

    async def test_ten_minutes_requires_confirmation_then_fresh_inspection(self):
        token = await self.pause_and_reconnect()
        self.age_pause(token, 600)
        await self.assert_resume_blocked(token)
        self.assertIn(token, self.server.paused)
        await self.read("budget.update")
        self.session.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check the app"'], 1))
        self.post("task.resume", resume_id=token, text="resume", confirmed=True)
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "inspect")
        self.session.router.stream_plan.assert_not_awaited()
        self.post("ax.elements", cmd_id=action["cmd_id"], **self.target)
        self.post("action.result", cmd_id=action["cmd_id"], **verified("Inspected"))
        await self.read("task.progress")
        await self.status("handoff")
        self.session.router.stream_plan.assert_awaited_once()

    async def test_31_minutes_blocks_even_confirmed_resume(self):
        token = await self.pause_and_reconnect()
        self.age_pause(token, 1860)
        await self.assert_resume_blocked(token, confirmed=True)
        self.assertNotIn(token, self.server.paused)

    async def test_offline_stop_before_reconnect(self):
        token = await self.pause_and_reconnect()
        self.options = dict(self.options, revoked_tasks=[token])
        await self.reconnect("third")
        self.assertNotIn(token, self.server.paused)
        await self.assert_resume_blocked(token, confirmed=True)

    async def test_queued_resume_cannot_beat_stop_handshake(self):
        token = await self.pause_and_reconnect()
        await self.close()
        self.sid = None
        self.handle = asyncio.create_task(self.server.handle_connection(self))
        self.post("session.create", owner_nonce="third", owner_proof=make_owner_proof(self.owner_token, "third"),
                  **dict(self.options, revoked_tasks=[token]))
        created = await self.read("session.created")
        self.sid = created.session
        self.session = self.server.sessions[self.sid]
        self.assertIs(created.data["revocations_processed"], True)
        await self.assert_resume_blocked(token)

    async def test_private_correction_without_handshake_cannot_consume_grant(self):
        token = await self.pause_and_reconnect()
        self.options = {k: v for k, v in self.options.items() if k != "revoked_tasks"}
        await self.reconnect("third")
        self.post("task.resume", resume_id=token, text="resume", correction="Actually, use OTP 123456")
        self.assertEqual((await self.read("task.updated")).data, self.session.private_request_stop())
        self.assertIn(token, self.server.paused)

    async def test_missing_handshake_cannot_resume(self):
        token = await self.pause_and_reconnect()
        self.options = {k: v for k, v in self.options.items() if k != "revoked_tasks"}
        await self.reconnect("third")
        await self.assert_resume_blocked(token, confirmed=True)
