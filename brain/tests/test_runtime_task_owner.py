"""Real connection loop, synthetic observations and in-memory journals only."""
import asyncio
from dataclasses import replace
from unittest.mock import AsyncMock, patch
from uuid import UUID

if __package__:
    from .test_edit_review import ReviewFixture
    from .test_general_act import verified
else:
    from test_edit_review import ReviewFixture
    from test_general_act import verified

from canopy_brain.realtime.live_contract import LiveScope
from canopy_brain.task_plan import TaskPlan
from canopy_brain.task_references import TaskReferences
from canopy_brain.protocol import make_owner_proof
from canopy_brain.storage.journal import JournalStatus


class RuntimeOwnerTests(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, confirmations=True, revoked_tasks=[],
                   capabilities=["task.started", "capture.invalidation", "act.general.v1", "task.progress"])

    payload = '[[],[["app","Notes",[]],["text","Thursday",[1]]]]'
    paired = False

    async def park(self, *, probe=None, plain_action=False, binding_error=False, editor=False,
                   before_pause=False):
        target = dict(active_app="com.apple.Notes", window_id=42, elements=[], scan_status="complete",
                      scope_id="11111111-1111-1111-1111-111111111111")
        if editor:
            target.update(display_id=1, elements=[self.field])
        self.post("ax.elements", **dict(target, active_app="com.apple.TextEdit", window_id=41))
        waiting = asyncio.Event()
        followup = asyncio.Event() if plain_action else None
        plain_sent = False

        if self.paired:
            self.notifications = []
            receiver = self.session.observe_task_plan

            def observe(task, plan, count):
                receiver(task, plan, count)
                self.notifications.append((task, plan, count, self.session._plan_observation))

            self.session.observe_task_plan = observe

        async def plan(**kwargs):
            nonlocal plain_sent
            if waiting.is_set():
                if followup:
                    if plain_sent:
                        return "local:fixture", ['say "Check editor"'], 1
                    await followup.wait()
                    plain_sent = True
                    return "local:fixture", ["open Preview"], 1
                await asyncio.Future()
            if probe and not self.paired:
                task = next(iter(self.session.tasks.values()))
                self.plan = TaskPlan.parse(task.text, self.payload)
                self.session.observe_task_plan(task, self.plan, 0)
            waiting.set()
            prefix = f"plan 1 {self.payload} :: " if self.paired else ""
            return "local:fixture", [prefix + "open Notes"], 1

        self.session.router.stream_plan = plan
        self.post("input.text.append", text='open Notes then type "Thursday"')
        await self.read("task.started")
        token = (await self.read("task.progress")).data["id"]
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "open")
        if self.paired:
            self.assertEqual([event[2] for event in self.notifications], [0])
            self.plan = self.notifications[0][1]
            self.assertIs(self.session._plan_observation.plan, self.plan)
        self.post("ax.elements", cmd_id=action["cmd_id"], **target)
        self.post("action.result", cmd_id=action["cmd_id"], **verified("Foreground app verified"))
        progress = (await self.read("task.progress")).data
        self.assertEqual([step["done"] for step in progress["steps"]], [True, False])
        task = next(iter(self.session.tasks.values()))
        if self.paired:
            self.assertEqual([event[2] for event in self.notifications], [0, 1])
            owner, observed, _, binding = self.notifications[-1]
            self.assertIs(owner, task)
            if binding_error:
                self.assertIsNone(binding)
            else:
                self.assertIs(binding.plan, observed)
                self.assertIs(binding.result, observed.results[0])
            self.assertEqual(observed.results[0].cmd_id, action["cmd_id"])
            self.assertIsNone(self.session._verified_command)
        elif probe:
            observed = self.plan.observe(1, task.verified_prefix, cmd_id=action["cmd_id"])
        if before_pause:
            return task
        if probe:
            self.assertEqual(len(observed.results), 1)
            probe(task, observed)
        if followup:
            followup.set()
            return (await self.read("action.execute")).data, target
        self.session.mail_selection = (self.session.observation_id, "synthetic")
        unused = self.session.permits.issue(session_id=self.sid, cmd_id="unused",
                                            target_app=target["active_app"], frame_seq=1)
        self.post("task.pause")
        await self.read("task.pausing")
        paused = (await self.read("task.paused")).data
        self.assertEqual(paused, dict(resume_id=token, uncertain=False))
        self.assertIsNone(self.session._plan_observation)
        if probe:
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNone(self.session._plan_observation)
        self.assertIsNone(self.session.mail_selection)
        self.assertEqual(self.session.permits.consume(unused), (False, "permit_session_revoked"))
        self.post("action.result", cmd_id=action["cmd_id"], **verified("Foreground app verified"))
        await self.close()
        self.assertIn(token, self.server.paused)
        self.sid = None
        self.handle = asyncio.create_task(self.server.handle_connection(self))
        self.post("session.create", owner_nonce="next", owner_proof=make_owner_proof(self.owner_token, "next"),
                  **self.options)
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]
        self.session.router.stream_plan = AsyncMock(return_value=("local:fixture", ['say "Check editor"'], 1))
        target["scope_id"] = "22222222-2222-2222-2222-222222222222"
        self.post("ax.elements", **target)
        return token, target

    async def test_corrected_task_rechecks_without_reopening_or_claiming_completion(self):
        token, target = await self.park()
        self.post("task.resume", resume_id=token, text="resume", correction="actually, use Friday")
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "inspect")
        self.post("ax.elements", cmd_id=action["cmd_id"], **target)
        self.post("action.result", cmd_id=action["cmd_id"], **verified("Inspected"))
        await self.read("task.progress")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["text"], 'open Notes then type "Friday"')
        self.assertEqual(task["status"], "handoff")
        self.assertEqual([step["done"] for step in task["steps"]], [True, False])
        self.assertNotIn(token, self.server.paused)

    async def blocked(self, private, kind, correction):
        token, _ = await self.park()
        journal = self.server.private_journal if private else self.server.journal
        row = journal.record_intent(session_id="previous", permit_id="fixture", command_kind=kind,
                                    target_app="example.other")
        self.assertTrue(journal.mark(row, JournalStatus.UNCERTAIN, reason="timeout"))
        self.post("task.resume", resume_id=token, text="resume", correction=correction)
        await self.read("task.started")
        await self.status("blocked")
        self.session.router.stream_plan.assert_not_awaited()
        self.assertEqual([entry.action_id for entry in journal.unresolved()], [row])
        self.assertNotIn(token, self.server.paused)

    async def test_mail_fences_plain_continue(self):
        await self.blocked(False, "mail.send", "")

    async def test_private_drawing_fences_correction(self):
        await self.blocked(True, "draw.box", "actually, use Friday")

    async def test_stale_stop_during_inspection_discards_late_result(self):
        token, target = await self.park()
        self.post("task.resume", resume_id=token, text="resume")
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "inspect")
        self.session.mail_selection = (self.session.observation_id, "synthetic")
        self.post("task.dismiss", task_id="stale", plan_revision=0)
        await self.status("stopped")
        self.assertIsNone(self.session.mail_selection)
        self.post("ax.elements", cmd_id=action["cmd_id"], **target)
        self.post("action.result", cmd_id=action["cmd_id"], **verified("Inspected"))
        await self.close()
        self.assertFalse(self.server.paused)
        self.session.router.stream_plan.assert_not_awaited()
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.assertTrue(self.outgoing.empty())

    async def test_missing_journal_authority_blocks_resume(self):
        token, _ = await self.park()
        self.session.other_history = None
        self.post("task.resume", resume_id=token, text="resume")
        await self.read("task.started")
        await self.status("blocked")
        self.session.router.stream_plan.assert_not_awaited()

    async def test_receipt_matches_exact_command_and_wait_retires_observation(self):
        def probe(task, observed):
            self.session.observe_task_plan(task, observed, 1)
            binding = self.session._plan_observation
            self.assertIsNotNone(binding)
            self.assertIs(binding.plan, observed)
            self.assertIs(binding.result, observed.results[0])
            self.assertNotIn(binding.result.cmd_id, str(task.to_dict()))

        await self.park(probe=probe)

    async def test_changed_command_cannot_claim_verified_receipt(self):
        def probe(task, observed):
            wrong = replace(observed.results[0], cmd_id="other")
            self.session.observe_task_plan(task, replace(observed, results=(wrong,)), 1)
            self.assertIsNone(self.session._plan_observation)
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNone(self.session._plan_observation)

        await self.park(probe=probe)

    async def test_revocation_drops_observation_and_rejects_late_result(self):
        def probe(task, observed):
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNotNone(self.session._plan_observation)
            self.session.revoke_capture_scope()
            self.assertIsNone(self.session._plan_observation)
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNone(self.session._plan_observation)

        await self.park(probe=probe)

    async def test_target_changed_between_dispatch_and_result_binding(self):
        def probe(task, observed):
            self.assertEqual(self.session._verified_command is None, self.paired)
            self.session.update_elements([], window_id=43)
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNone(self.session._plan_observation)

        await self.park(probe=probe)

    async def test_full_count_includes_unbound_receipt(self):
        def probe(task, observed):
            self.assertEqual(self.session._verified_command is None, self.paired)
            self.session.observe_task_plan(task, observed, 2)
            self.assertIsNone(self.session._plan_observation)

        await self.park(probe=probe)

    async def test_duplicate_is_idempotent_but_equal_replacement_cannot_inherit(self):
        def probe(task, observed):
            self.session.observe_task_plan(task, observed, 1)
            original = self.session._plan_observation
            self.assertIsNotNone(original)
            self.session.observe_task_plan(task, observed, 1)
            self.assertIs(self.session._plan_observation, original)
            self.assertIsNone(self.session._verified_command)
            self.session.observe_task_plan(task, replace(observed), 1)
            self.assertIsNone(self.session._plan_observation)
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNone(self.session._plan_observation)

        await self.park(probe=probe)

    async def test_replaced_plan_before_binding_rejects_late_result(self):
        def probe(task, observed):
            replacement = self.plan.revise('[[],[["app","Notes",[]],["text","Thursday",[1]]]]')
            self.session.observe_task_plan(task, replacement, 1)
            self.assertIsNone(self.session._plan_observation)
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNone(self.session._plan_observation)

        await self.park(probe=probe)

    async def test_duplicate_cannot_keep_binding_after_loss_of_receipt_proof(self):
        def probe(task, observed):
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNotNone(self.session._plan_observation)
            row = task.verified_prefix[-1]
            task.verified_prefix[-1] = dict(row, evidence="")
            try:
                self.session.observe_task_plan(task, observed, 1)
                self.assertIsNone(self.session._plan_observation)
            finally:
                task.verified_prefix[-1] = row

        await self.park(probe=probe)

    async def test_missing_prefix_cannot_be_rebuilt_from_plan_count(self):
        def probe(task, observed):
            row = task.verified_prefix.pop()
            try:
                self.session.observe_task_plan(task, observed, 1)
                self.assertIsNone(self.session._plan_observation)
            finally:
                task.verified_prefix.append(row)
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNone(self.session._plan_observation)

        await self.park(probe=probe)

    async def test_verified_result_without_native_revalidation_refuses_handle(self):
        def probe(task, observed):
            self.session.observe_task_plan(task, observed, 1)
            binding = self.session._plan_observation
            self.assertIsNotNone(binding)
            scope = LiveScope("com.apple.Notes", 42, task.task_id, self.session.scope_id, 1, "offline")
            checks = []
            refs = TaskReferences(scope, 1, current_plan=lambda _: binding.plan,
                                  revalidate=lambda *args: checks.append(args))
            cmd = binding.result.cmd_id
            self.assertFalse(refs.remember(cmd, UUID(int=1), scope=scope, plan_revision=1))
            self.assertEqual(len(checks), 1)
            self.assertIsNone(refs.resolve(cmd, scope=scope, plan_revision=1))

        await self.park(probe=probe)

    async def test_observer_error_drops_binding_without_losing_verified_step(self):
        journal = self.server.journal
        fences = []
        for history, kind in ((journal, "mail.send"), (self.server.private_journal, "draw.box")):
            row = history.record_intent(session_id="peer", permit_id="fixture", command_kind=kind,
                                        target_app="example.other")
            self.assertTrue(history.mark(row, JournalStatus.UNCERTAIN, reason="timeout"))
            fences.append((history, history.unresolved()))

        def probe(task, observed):
            if not self.paired:
                self.session.observe_task_plan(task, observed, 1)
            self.assertIsNone(self.session._plan_observation)
            self.assertIsNone(self.session._verified_command)
            self.assertEqual(len(task.verified_prefix), 1)
            self.assertEqual(task.commands_dispatched, 1)
            self.assertEqual(task.steps[0]["state"], "verified")
            self.assertEqual(task.commands_verified, 1)
            self.assertEqual(len(task.verified_inputs), 1)
            self.assertEqual(observed.results[0].cmd_id, intent.call_args.kwargs["action_id"])

        with (
            patch.object(journal, "record_intent", wraps=journal.record_intent) as intent,
            patch.object(journal, "mark", wraps=journal.mark) as mark,
            patch("canopy_brain.server.has_independent_readback_evidence",
                  side_effect=RuntimeError("unavailable")) as check,
        ):
            token, _ = await self.park(probe=probe, binding_error=True)
        check.assert_called_once()
        intent.assert_called_once()
        receipt, = [r for r in journal.recent() if r.status == JournalStatus.VERIFIED]
        self.assertEqual([(call.args[0], call.args[1]) for call in mark.call_args_list],
                         [(receipt.action_id, JournalStatus.DISPATCHED),
                          (receipt.action_id, JournalStatus.VERIFIED)])
        self.assertIn(token, self.server.paused)

        # Both the first resume and a replay must stop before any new command.
        for _ in range(2):
            self.post("task.resume", resume_id=token, text="resume")
            await self.read("task.started")
            await self.status("blocked")
            await self.read("budget.update")
            self.assertNotIn(token, self.server.paused)
            self.session.router.stream_plan.assert_not_awaited()
            for history, original in fences:
                self.assertEqual(history.unresolved(), original)
