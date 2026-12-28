"""Connection-level recovery, lifecycle and correction tests using synthetic evidence."""
from unittest.mock import patch
from uuid import UUID

from canopy_brain.commands import parse_command
from canopy_brain.task_correction import Intent
from canopy_brain.task_references import ReferenceEvidence
from dataclasses import replace

if __package__:
    from . import test_runtime_task_owner as runtime
else:
    import test_runtime_task_owner as runtime


class PairedOwnerTests(runtime.RuntimeOwnerTests):
    paired = True

    async def bound_task(self):
        task = await self.park(editor=True, before_pause=True)
        self.assertIsNotNone(self.session._task_lifecycle)
        self.assertIs(self.session._plan_observation.task, task)
        return task

    async def blocked_command(self, task):
        # Refuse before dispatch so no downstream cleanup can mask stale state.
        with patch.object(self.session.privacy, "scrub_area", return_value=("", True)):
            result = await self.session.process_command(parse_command('type "Friday"'), task=task)
        self.assertEqual(result["status"], "blocked")
        self.assertTrue(self.outgoing.empty())

    async def test_command_admission_closes_lifecycle_even_on_refusal(self):
        task = await self.bound_task()
        binding = self.session._plan_observation
        lifecycle = self.session._task_lifecycle
        with patch.object(lifecycle, "close", wraps=lifecycle.close) as close:
            await self.blocked_command(task)
            close.assert_called_once()
        self.assertIsNone(self.session._task_lifecycle)
        self.assertIs(self.session._plan_observation, binding)

    async def test_changed_window_drops_binding_before_command_refusal(self):
        task = await self.bound_task()
        self.session.observed_window_id += 1
        await self.blocked_command(task)
        self.assertIsNone(self.session._plan_observation)

    async def test_stop_all_drops_binding_before_disconnect(self):
        await self.bound_task()
        disconnect = self.session.router.close_connections

        def check_disconnect():
            self.assertIsNone(self.session._task_lifecycle)
            self.assertIsNone(self.session._plan_observation)
            return disconnect()

        with patch.object(self.session.router, "close_connections", side_effect=check_disconnect) as close:
            self.session.stop_all()
            close.assert_called_once()

    async def test_duplicate_notification_rejects_longer_owner_prefix(self):
        task = await self.bound_task()
        plan = self.session._plan_observation.plan
        task.verified_prefix.append(task.verified_prefix[0].copy())
        self.session.observe_task_plan(task, plan, 1)
        self.assertIsNone(self.session._plan_observation)
        self.assertIsNone(self.session._task_lifecycle)

    async def test_stale_revision_cannot_rebind(self):
        def probe(task, observed):
            self.session.observe_task_plan(task, replace(observed, plan_revision=0), 1)
            self.assertIsNone(self.session._plan_observation)
            self.session.observe_task_plan(task, observed, 1)
            self.assertIsNone(self.session._plan_observation)

        await self.park(probe=probe)

    async def test_plain_action_drops_prior_plan_before_dispatch(self):
        action, target = await self.park(plain_action=True)
        self.assertEqual(action["kind"], "open")
        self.assertEqual([event[2] for event in self.notifications], [0, 1, 1])
        self.assertIsNone(self.notifications[-1][1])
        self.assertIsNone(self.session._plan_observation)
        self.assertIsNone(self.session._verified_command)

        target.update(active_app="com.apple.Preview", window_id=43)
        self.post("ax.elements", cmd_id=action["cmd_id"], **target)
        self.post("action.result", cmd_id=action["cmd_id"], **runtime.verified("Foreground app verified"))
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], "handoff")
        self.assertEqual(task["commands_dispatched"], 2)
        self.assertFalse(task["steps"][1]["done"])
        self.assertEqual([event[2] for event in self.notifications], [0, 1, 1, 2])
        self.assertIsNone(self.notifications[3][1])
        self.assertIsNone(self.notifications[3][3])

    async def test_correction_retires_reference_and_only_verifies_remaining_edit(self):
        handle = UUID(int=7)

        def capture(task, plan):
            nonlocal lifecycle, original, command
            lifecycle = self.session._task_lifecycle
            self.assertIsNotNone(lifecycle)
            pause = patch.object(lifecycle, "interrupt", wraps=lifecycle.interrupt)
            self.interrupt = pause.start()
            self.addCleanup(pause.stop)
            original = task.verified_prefix[0].copy()
            command = plan.results[0].cmd_id
            with patch.object(lifecycle, "_revalidate", return_value=ReferenceEvidence((handle,), True, True)):
                self.assertTrue(lifecycle.remember(command, handle))
                self.assertEqual(lifecycle.resolve(command), handle)

        lifecycle = original = command = None
        token, target = await self.park(probe=capture, editor=True)
        self.interrupt.assert_called_once()
        self.assertEqual(self.interrupt.call_args.args[0].intent, Intent.PAUSE)
        opening, = self.server.journal.recent()
        self.assertEqual(opening.status, runtime.JournalStatus.VERIFIED)
        with patch.object(lifecycle, "_revalidate") as check:
            self.assertIsNone(lifecycle.resolve(command))
            self.assertFalse(lifecycle.remember(command, handle))
            check.assert_not_called()
        planner = self.session.router.stream_plan
        planner.side_effect = [("local:fixture", [line], 1) for line in ('type "Friday"', 'done "Done"', "complete")]
        self.post("task.resume", resume_id=token, text="resume", correction="actually, use Friday")
        await self.read("task.started")
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        planner.assert_not_awaited()
        self.post("ax.elements", cmd_id=inspect["cmd_id"], **target)
        self.post("action.result", cmd_id=inspect["cmd_id"], **runtime.verified("Inspected"))
        progress = (await self.read("task.progress")).data
        self.assertNotEqual(progress["id"], token)
        self.assertEqual([s["done"] for s in progress["steps"]], [True, False])
        edit = (await self.read("action.execute")).data
        self.assertEqual((edit["kind"], edit["args"]["text"], edit["args"]["review"]),
                         ("type", "Friday", "required"))
        self.post("ax.elements", cmd_id=edit["cmd_id"], **target)
        self.post("action.result", cmd_id=edit["cmd_id"], approved=True,
                  **runtime.verified("AX selection replacement matched"))
        await self.read("task.progress")
        await self.status("completed")
        await self.read("budget.update")
        task, = self.session.tasks.values()
        self.assertEqual(task.verified_prefix[0], original)
        self.assertEqual([row["action"] for row in task.verified_prefix], ["open", "type"])
        self.assertEqual(task.commands_verified, 2)
        self.assertIn(opening, self.server.journal.recent())
        self.post("task.resume", resume_id=token, text="resume")
        await self.read("task.started")
        await self.status("blocked")
        await self.read("budget.update")
        self.assertEqual(planner.await_count, 3)

    async def test_duplicate_preserves_lifetime_and_native_proof_is_required(self):
        def probe(task, plan):
            lifecycle = self.session._task_lifecycle
            self.assertIsNotNone(lifecycle)
            self.session.observe_task_plan(task, plan, 1)
            self.assertIs(self.session._task_lifecycle, lifecycle)
            self.assertFalse(lifecycle.remember(plan.results[0].cmd_id, UUID(int=1)))

        await self.park(probe=probe, editor=True)

    async def test_new_private_write_fence_disables_existing_lifecycle(self):
        def probe(task, plan):
            lifecycle = self.session._task_lifecycle
            self.assertIsNotNone(lifecycle)
            journal = self.server.private_journal
            row = journal.record_intent(session_id="peer", permit_id="fixture",
                                        command_kind="draw.box", target_app="example.other")
            self.assertTrue(journal.mark(row, runtime.JournalStatus.UNCERTAIN, reason="timeout"))
            with patch.object(lifecycle, "_revalidate") as check:
                self.assertFalse(lifecycle.remember(plan.results[0].cmd_id, UUID(int=1)))
                check.assert_not_called()

        await self.park(probe=probe, editor=True)

    async def test_correction_cannot_reopen_verified_application(self):
        token, target = await self.park(editor=True)
        receipts = self.server.journal.recent()
        self.session.router.stream_plan.return_value = ("local:fixture", ["open Notes"], 1)
        self.post("task.resume", resume_id=token, text="resume", correction="actually, use Friday")
        await self.read("task.started")
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        self.post("ax.elements", cmd_id=inspect["cmd_id"], **target)
        self.post("action.result", cmd_id=inspect["cmd_id"], **runtime.verified("Inspected"))
        await self.read("task.progress")
        await self.status("unverified")
        task, = self.session.tasks.values()
        self.assertEqual((task.commands_dispatched, task.commands_verified), (1, 1))
        self.assertEqual([s["done"] for s in task.steps], [True, False])
        self.assertEqual(self.server.journal.recent(), receipts)

    async def check_late_fence(self, private, *, lose_history=False):
        token, target = await self.park(editor=True)
        planner = self.session.router.stream_plan
        day = "Friday" if private else "Thursday"
        planner.return_value = ("local:fixture", [f'type "{day}"'], 1)
        self.post("task.resume", resume_id=token, text="resume", correction="actually, use Friday" if private else "")
        await self.read("task.started")
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        planner.assert_not_awaited()

        journals = self.server.journal, self.server.private_journal
        journal = self.server.private_journal if private else self.server.journal
        if lose_history:
            self.session.other_history = None
        else:
            row = journal.record_intent(session_id="other", permit_id="fixture",
                                        command_kind="draw.box" if private else "mail.send",
                                        target_app="example.other")
            self.assertTrue(journal.mark(row, runtime.JournalStatus.UNCERTAIN, reason="timeout"))
        before = [j.recent() for j in journals]
        with patch.object(self.session.permits, "issue", wraps=self.session.permits.issue) as issue:
            self.post("ax.elements", cmd_id=inspect["cmd_id"], **target)
            self.post("action.result", cmd_id=inspect["cmd_id"], **runtime.verified("Inspected"))
            await self.read("task.progress")
            await self.status("handoff")
            issue.assert_not_called()
        planner.assert_awaited_once()
        self.assertEqual([j.recent() for j in journals], before)
        if not lose_history:
            self.assertEqual([entry.action_id for entry in journal.unresolved()], [row])
        self.assertIsNone(self.session.desktop.pending)
        task, = self.session.tasks.values()
        self.assertEqual([r["action"] for r in task.verified_prefix], ["open"])

    async def test_mail_arriving_during_continue_inspection_blocks_signing(self):
        await self.check_late_fence(False)

    async def test_private_drawing_arriving_during_correction_inspection_blocks_signing(self):
        await self.check_late_fence(True)

    async def test_losing_history_during_inspection_blocks_signing(self):
        await self.check_late_fence(False, lose_history=True)
