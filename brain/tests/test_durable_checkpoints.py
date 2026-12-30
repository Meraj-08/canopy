"""No desktop, provider, speech or real owner credential."""
import asyncio
import importlib.util
import sqlite3
import sys
import tempfile
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from itertools import product
from pathlib import Path
from unittest.mock import AsyncMock, patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
if __package__:
    from .checkpoint_scenario import Segment, segment
    from .test_general_act import GeneralActFixture, button, verified
else:
    from checkpoint_scenario import Segment, segment
    from test_general_act import GeneralActFixture, button, verified

from canopy_brain.goal_check import task_steps
from canopy_brain.protocol import ExecutionMode
from canopy_brain.providers import BudgetExceededError
from canopy_brain.server import CanopyBrainServer, TaskRecord
from canopy_brain.storage.checkpoints import CheckpointStore, PAUSE_SECONDS, REVIEW_AFTER_SECONDS
from canopy_brain.safety import DispatchPermit
from canopy_brain.task_progress import target_context

OWNER = "fixture-owner-for-isolated-recovery-tests"
durable = unittest.skipUnless(importlib.util.find_spec("cryptography"), "install checkpoints extra")


@durable
class DurableCheckpoints(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.db = Path(temp.name) / "resume.sqlite"
        self.store = CheckpointStore(self.db, OWNER)

    def test_authenticated_loopback_only(self):
        for options in ({}, dict(owner_token="short"), dict(host="0.0.0.0", owner_token=OWNER)):
            with self.assertRaises(ValueError):
                CanopyBrainServer(checkpoint_db=self.db, **options)

    def test_restart_and_concurrent_claim(self):
        self.store.save("id", {"text": "private fixture"})
        self.assertIsNone(CheckpointStore(self.db, OWNER + "x").take("id", True))
        self.assertEqual(self.db.stat().st_mode & 0o777, 0o600)
        other = CheckpointStore(self.db, OWNER)
        with ThreadPoolExecutor(2) as pool:
            results = list(pool.map(lambda s: s.take("id", True), [other, self.store]))
        self.assertCountEqual(results, [None, {"text": "private fixture"}])

    def test_expiry_confirmation_rollback_and_corruption(self):
        for age, needs_review, valid in [(REVIEW_AFTER_SECONDS, True, True),
                                         (PAUSE_SECONDS, False, False), (-10, False, False)]:
            with patch("canopy_brain.storage.checkpoints.time.time", return_value=100):
                self.store.save("id", {"ok": True})
            with patch("canopy_brain.storage.checkpoints.time.time", return_value=100 + age):
                if needs_review:
                    self.assertIsNone(self.store.take("id", False))
                self.assertEqual(self.store.take("id", True), {"ok": True} if valid else None)
                self.assertIsNone(self.store.take("id", True))
        self.store.save("id", {"ok": True})
        with sqlite3.connect(self.db) as db:
            db.execute("UPDATE drive_pauses SET sealed = zeroblob(length(sealed))")
        db.close()
        self.assertIsNone(self.store.take("id", True))

    def test_busy_database_declines_claim(self):
        server = CanopyBrainServer(owner_token=OWNER, checkpoint_db=self.db)
        self.store.save("id", {"ok": True})
        db = sqlite3.connect(self.db)
        self.addCleanup(db.close)
        db.execute("BEGIN IMMEDIATE")
        with self.assertRaises(sqlite3.OperationalError):
            server._resume_checkpoint("id", True)
        db.rollback()
        self.assertEqual(self.store.take("id", True), {"ok": True})

    async def test_restored_canvas_or_unknown_checkpoint_cannot_resume_after_history_clear(self):
        for marker in (True, None):
            for confirmed, spoken in ((False, False), (True, False), (False, True)):
                with self.subTest(marker=marker, confirmed=confirmed, spoken=spoken):
                    paused = await segment(dict(db=str(self.db), words=["amber", "blue"], index=0,
                                                token=None, ref=2, delay=0, disruption="pause"))
                    token = paused["token"]
                    payload = self.store.take(token, True)
                    self.assertIs(payload["task"].pop("canvas_dispatched"), False)
                    if marker:
                        payload["task"]["canvas_dispatched"] = True
                    self.store.save(token, payload)
                    client = Segment()
                    client.server_options = dict(checkpoint_db=self.db)
                    await client.asyncSetUp()
                    try:
                        self.assertTrue(client.session._resume_history_clear())
                        client.session.router.stream_plan = AsyncMock()
                        client.post("ax.elements", active_app="com.apple.TextEdit",
                                    elements=[dict(client.field, ref=2)], window_id=41,
                                    scope_id=str(uuid.uuid4()), scan_status="complete")
                        client.post("task.resume", resume_id=token, text="resume", confirmed=confirmed,
                                    spoken_takeover=spoken)
                        await client.read("task.started")
                        await client.status("blocked")
                        client.session.router.stream_plan.assert_not_awaited()
                        self.assertIsNone(client.session.desktop.pending)
                        self.assertIsNone(self.store.take(token, True))
                    finally:
                        await client.close()

    async def test_busy_resume_keeps_id_until_reconnect_revokes_it(self):
        paused = await segment(dict(db=str(self.db), words=["amber", "blue"], index=0,
                                    token=None, ref=2, delay=0, disruption="pause"))
        token = paused["token"]
        client = Segment()
        client.server_options = dict(checkpoint_db=self.db)
        await client.asyncSetUp()
        try:
            db = sqlite3.connect(self.db)
            try:
                db.execute("BEGIN IMMEDIATE")
                client.post("task.resume", resume_id=token, text="resume", confirmed=True)
                error = (await client.read("error")).data
                self.assertEqual(error["code"], "checkpoint_unavailable")
                self.assertNotIn(token, str(error))
                await asyncio.wait_for(client.handle, 1)
                self.assertTrue(client.outgoing.empty())  # No task.started or terminal task.updated.
                self.assertEqual(db.execute("SELECT count(*) FROM drive_pauses").fetchone()[0], 1)
            finally:
                db.close()
        finally:
            await client.close()

        # DrivePause.stop queues the pending ID on disconnect. The next
        # authenticated handshake must revoke it before accepting more work.
        retry = Segment()
        retry.server_options = client.server_options
        retry.options = dict(retry.options, revoked_tasks=[token])
        await retry.asyncSetUp()
        try:
            self.assertIsNone(self.store.take(token, True))
            retry.post("task.resume", resume_id=token, text="resume", confirmed=True)
            await retry.read("task.started")
            await retry.status("blocked")
        finally:
            await retry.close()

    def test_revocation_and_bound(self):
        for i in range(17):
            self.store.save(str(i), {"index": i})
        self.assertIsNone(self.store.take("0", True))
        CanopyBrainServer(owner_token=OWNER, checkpoint_db=self.db)._revoke_checkpoint("16")
        self.assertIsNone(self.store.take("16", True))

    async def test_busy_revocation_requires_retry_after_restart(self):
        for message in ("task.dismiss", "live.stop", "task.resume"):
            with self.subTest(message=message):
                paused = await segment(dict(db=str(self.db), words=["amber", "blue"], index=0,
                                            token=None, ref=2, delay=0, disruption="pause"))
                token = paused["token"]
                client = Segment()
                client.server_options = dict(checkpoint_db=self.db)
                await client.asyncSetUp()
                try:
                    db = sqlite3.connect(self.db)
                    try:
                        db.execute("BEGIN IMMEDIATE")
                        args = dict(text="resume", correction="Actually, use OTP 123456") if message == "task.resume" else {}
                        client.post(message, resume_id=token, **args)
                        error = (await client.read("error")).data
                        self.assertEqual(error["code"], "bad_revocations")
                        self.assertNotIn("123456", str(error))
                        self.assertIn(token, client.server._failed_revocations)
                    finally:
                        db.close()
                    self.assertIsNone(client.server._resume_checkpoint(token, True))
                finally:
                    await client.close()

                # The client keeps the failed ID until the next handshake succeeds.
                retry = Segment()
                retry.server_options = client.server_options
                retry.options = dict(retry.options, revoked_tasks=[token])
                await retry.asyncSetUp()
                try:
                    self.assertIsNone(self.store.take(token, True))
                finally:
                    await retry.close()

    async def test_dismiss_on_paused_socket_does_not_acknowledge_failed_revocation(self):
        client = Segment()
        try:
            paused = await client.play(db=str(self.db), words=["amber", "blue"], index=0,
                                       token=None, ref=2, delay=0, disruption="pause")
            with patch.object(client.server.checkpoints, "discard", side_effect=sqlite3.OperationalError):
                client.post("task.dismiss")
                self.assertEqual((await client.read("error")).data["code"], "bad_revocations")
                self.assertTrue(client.session.stopped)
                self.assertIn(paused["token"], client.server._failed_revocations)
            client.post("task.dismiss")
            await client.status("stopped")
            self.assertIsNone(self.store.take(paused["token"], True))
        finally:
            await client.close()

    async def test_real_server_restart(self):
        words = ["amber", "cobalt", "silver"]
        for ending in ("finish", "redirect", "duplicate", "uncertain"):
            with self.subTest(ending=ending):
                token = None
                for i in range(3):
                    result = await segment(dict(db=str(self.db), words=words, index=i, token=token,
                                                ref=7 + i, delay=0,
                                                disruption=ending if i == 2 or ending == "uncertain" else "pause"))
                    if token:
                        self.assertIsNone(self.store.take(token, True))
                    token = result.get("token")
                    if not token:
                        break
                    self.assertEqual(result["word"], words[i])
                    for path in self.db.parent.iterdir():
                        for value in (token, OWNER, *words, "Draft", result["permit"]):
                            self.assertNotIn(value.encode(), path.read_bytes())
                self.assertEqual(result["result"], {"finish": "completed", "uncertain": "uncertain"}.get(ending, "blocked"))


class RecoveryChanges(GeneralActFixture):
    def setUp(self):
        super().setUp()
        self.s.scope_id = "fresh"
        self.s.scan_status = "complete"
        self.editor = button(1, "Draft", "AXTextArea", focused=True)
        self.s.update_elements([self.editor], window_id=41)

    def saved(self):
        task = TaskRecord("old", 'first type "blue" then type "green"',
                          mode="drive", checkpoint_target=(self.s.active_app, 41),
                          checkpoint_context=target_context(self.s.elements))
        return task, self.s.route_digest(), self.s.budget.__class__(max_calls=4, calls=1), "previous", self.s.active_app, 41, None

    async def test_background_queue_cannot_save_or_resume_drive_work(self):
        server = CanopyBrainServer()
        saved = self.saved()
        for mode, scoped in [(ExecutionMode.BACKGROUND, False), (ExecutionMode.DRIVE, True)]:
            with self.subTest(mode=mode, scoped=scoped):
                self.s.mode = mode
                self.s.scoped_background = scoped
                self.assertFalse(server._pause(self.s, saved[0]))
                self.assertFalse(server.paused)
                self.assertEqual((await self.s.resume_task(saved, "resume"))["task"]["status"], "blocked")
                self.assertFalse(self.commands)

    @durable
    async def test_background_origin_cannot_be_promoted_after_restart(self):
        with tempfile.TemporaryDirectory() as directory:
            options = dict(owner_token=OWNER, checkpoint_db=Path(directory) / "resume.sqlite")
            server = CanopyBrainServer(**options)
            saved = self.saved()
            task = saved[0]
            task.steps = [dict(done=False)]
            task.mode = "background"
            self.s.mode = ExecutionMode.BACKGROUND
            self.s.scoped_background = True
            self.assertFalse(server._pause(self.s, task))
            self.assertIsNone(CanopyBrainServer(**options)._resume_checkpoint(task.resume_id, True))

            # Foreground takeover drops the queue marker. The original mode still applies.
            self.setUp()
            self.s.router.stream_plan = AsyncMock()
            self.assertFalse(server._pause(self.s, task))
            self.assertEqual((await self.s.resume_task(saved, "resume"))["task"]["status"], "blocked")
            self.s.router.stream_plan.assert_not_awaited()
            self.assertFalse(self.commands)

            # Simulate an older writer that allowed a background record to reach disk.
            task.mode = "drive"
            self.assertTrue(server._pause(self.s, task))
            payload = server.checkpoints.take(task.resume_id, True)
            payload["task"]["mode"] = "background"
            server.checkpoints.save(task.resume_id, payload)
            restarted = CanopyBrainServer(**options)
            self.assertIsNone(restarted._resume_checkpoint(task.resume_id, True))
            self.assertIsNone(restarted.checkpoints.take(task.resume_id, True))

    @durable
    async def test_textedit_resume_reauthorizes_save_without_retyping(self):
        app = "com.apple.TextEdit"
        self.s.active_app = app
        self.s.scope_id = "original"
        self.s.update_elements([self.editor], window_id=41)
        stamp = "a" * 64
        with tempfile.TemporaryDirectory() as directory:
            options = dict(owner_token=OWNER, checkpoint_db=Path(directory) / "resume.sqlite")
            server = CanopyBrainServer(**options)
            paused = []

            async def checkpoint(task):
                if task.verified_prefix and not paused:
                    self.assertTrue(server._pause(self.s, task))
                    paused.append(task.resume_id)

            self.s.on_progress = checkpoint
            typed = dict(verified("AX selection replacement matched"), edit_stamp=stamp)
            await self.run_goal(['type "Ready"', 'say "Check the document"'],
                                [(typed, [self.editor], app, 41)], 'First type "Ready", then save.')
            self.setUp()
            self.s.active_app = app
            self.s.update_elements([self.editor], window_id=41)
            saved = CanopyBrainServer(**options)._resume_checkpoint(paused[0], False)
            self.outcomes = [(verified("Inspected"), [self.editor], app, 41),
                             (dict(verified("Saved document matched exact text"), edit_stamp=stamp,
                                   approved=True), [self.editor], app, 41)]
            self.s.router.stream_plan = AsyncMock(side_effect=[
                ("local:fixture", [line], 1) for line in ("press cmd+s", 'done "Finished"', "complete")])
            result = await self.s.resume_task(saved, "resume")
            self.assertEqual(result["task"]["status"], "completed", result)
            self.assertEqual([c["kind"] for c in self.commands], ["inspect", "press"])
            self.assertEqual(self.commands[-1]["args"]["review"], "required")
            command = self.commands[-1]
            self.assertEqual(command["args"]["save_stamp"], stamp)
            permit = DispatchPermit(**command["permit"])
            self.assertEqual(command["action_proof"], self.s.permits.action_proof(command, permit))
            changed = dict(command, args=dict(command["args"], save_stamp="b" * 64))
            self.assertNotEqual(command["action_proof"], self.s.permits.action_proof(changed, permit))
            self.assertNotIn(stamp, repr(result))
            self.assertNotIn(stamp, repr(self.s.router.stream_plan.await_args_list))

    @durable
    async def test_reminder_proof_survives_restart_without_replaying_toggle(self):
        app = "com.apple.reminders"
        controls = [button(1, "Tickets", "AXCheckBox")]
        goal = "Tick off Tickets in Reminders, then open Notes."
        self.s.active_app = app
        self.s.update_elements(controls, window_id=41)
        row = dict(action="ax_press", before=app, after=app, control_in_goal="Tickets",
                   evidence="AX control changed from 0 to 1", unique_control=True)
        task = TaskRecord("old", goal, mode="drive", steps=task_steps(goal),
                          checkpoint_target=(app, 41), checkpoint_context=target_context(self.s.elements),
                          verified_prefix=[row], restored_effects=["prior-effect"])
        with tempfile.TemporaryDirectory() as directory:
            options = dict(owner_token=OWNER, checkpoint_db=Path(directory) / "resume.sqlite")
            self.assertTrue(CanopyBrainServer(**options)._pause(self.s, task))
            self.setUp()
            self.s.active_app = app
            self.s.update_elements(controls, window_id=41)
            saved = CanopyBrainServer(**options)._resume_checkpoint(task.resume_id, False)
            self.outcomes = [(verified("Inspected"), controls, app, 41),
                             (verified("Foreground app verified"), [], "com.apple.Notes", 42)]
            self.s.router.stream_plan = AsyncMock(side_effect=[
                ("local:fixture", [line], 1) for line in ("open Notes", 'done "Finished"', "complete")])
            result = await self.s.resume_task(saved, "resume")
            self.assertEqual(result["task"]["status"], "completed", result)
            self.assertEqual([c["kind"] for c in self.commands], ["inspect", "open"])
            self.assertNotIn("unique_control", self.s.router.stream_plan.await_args.kwargs["prompt"])

    @durable
    async def test_drive_resume_after_restart_still_inspects_before_edit(self):
        with tempfile.TemporaryDirectory() as directory:
            options = dict(owner_token=OWNER, checkpoint_db=Path(directory) / "resume.sqlite")
            task = self.saved()[0]
            task.steps = [dict(done=False)]
            self.assertTrue(CanopyBrainServer(**options)._pause(self.s, task))
            self.setUp()
            saved = CanopyBrainServer(**options)._resume_checkpoint(task.resume_id, False)
            self.outcomes = [(verified(evidence), [self.editor], self.s.active_app, 41)
                             for evidence in ("Inspected", "AX selection replacement matched")]
            self.s.router.stream_plan = AsyncMock(side_effect=[
                ("local:fixture", ['type "blue"'], 1), ("local:fixture", ['say "Check the draft"'], 1)])
            result = await self.s.resume_task(saved, "resume")
            self.assertTrue(result["task"]["steps"][0]["done"])
            self.assertEqual([c["kind"] for c in self.commands], ["inspect", "type"])
            self.assertEqual(self.commands[-1]["args"]["review"], "required")

    @durable
    async def test_session_only_state_is_absent_even_from_decrypted_payload(self):
        with tempfile.TemporaryDirectory() as directory:
            server = CanopyBrainServer(owner_token=OWNER, checkpoint_db=Path(directory) / "resume.sqlite")
            task = self.saved()[0]
            task.steps = [dict(done=False)]
            self.s.live_bridge = "fixture-private-live"
            self.s.app_hints = "fixture-private-hints"
            self.s.latest_frame_jpeg = b"fixture-private-frame"
            self.s.window_text = "fixture-private-screen"
            self.s.review = "fixture-private-approval"
            self.assertTrue(server._pause(self.s, task))
            payload = server.checkpoints.take(task.resume_id, True)
            self.assertIsNotNone(payload)
            self.assertNotIn("fixture-private", str(payload))
            self.assertNotIn(OWNER, str(payload))
            self.assertNotIn(task.resume_id, str(payload))

    async def test_exhausted_call_cap_survives_resume(self):
        saved = self.saved()
        saved[2].calls = 4
        self.assertEqual((await self.s.resume_task(saved, "resume"))["task"]["status"], "blocked")
        self.assertEqual(self.s.budget.max_calls, 4)
        self.assertEqual(self.s.budget.calls, 4)
        self.assertFalse(self.commands)

    async def test_wrong_editor_or_missing_consent_blocks_before_inspection(self):
        saved = self.saved()
        self.s.update_elements([button(1, "Other", "AXTextArea", focused=True)], window_id=41)
        self.assertEqual((await self.s.resume_task(saved, "resume"))["task"]["status"], "blocked")
        self.s.update_elements([self.editor], window_id=41)
        self.s.review_enabled = False
        self.assertEqual((await self.s.resume_task(saved, "resume"))["task"]["status"], "blocked")
        self.assertFalse(self.commands)

    async def test_completed_suffix_cannot_add_another_edit(self):
        saved = self.saved()
        saved[0].text = 'type "blue"'
        self.outcomes = [(verified(evidence), [self.editor], self.s.active_app, 41)
                         for evidence in ("Inspected", "AX selection replacement matched")]
        self.s.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ['type "blue"'], 1), ("local:fixture", ['type "extra"'], 1)])
        reply = await self.s.resume_task(saved, "resume")
        self.assertEqual(reply["task"]["status"], "blocked")
        self.assertEqual([c["kind"] for c in self.commands], ["inspect", "type"])
        self.assertEqual(self.commands[-1]["args"]["review"], "required")

    async def test_switching_window_while_planning_cannot_rebind(self):
        async def plan(**_):
            self.s.update_elements([self.editor], window_id=42)
            return "local:fixture", ['type "blue"'], 1
        self.s.router.stream_plan = plan
        outcome = await self.s.run_task(self.saved()[0].text)
        self.assertEqual(outcome["task"]["status"], "stale")
        self.assertFalse(self.commands)

    async def test_resumed_assignment_rechecks_selection_after_wait(self):
        for role, changed in (("AXRow", True), ("AXTab", True), ("AXRow", False)):
            with self.subTest(role=role, changed=changed):
                self.setUp()
                before = [button(1, "Alice", role, selected=True, focused=True),
                          button(2, "City", "AXTextField")]
                after = [button(3, "Bob" if changed else "Alice", role, selected=True),
                         button(4, "City", "AXTextField", focused=True)]
                self.s.update_elements(before, window_id=41)
                saved = self.saved()
                saved[0].text = 'Set "City" to "Paris"'
                self.outcomes = [(verified("Inspected"), controls, self.s.active_app, 41)
                                 for controls in (before, after)]
                self.outcomes.append((verified("AX field value matched"), after, self.s.active_app, 41))
                self.s.router.stream_plan = AsyncMock(side_effect=[
                    ("local:fixture", [line], 1) for line in ('wait 50', 'ax_set #4 "Paris"', 'done "ok"', "complete")])
                result = await self.s.resume_task(saved, "resume")
                self.assertEqual([c["kind"] for c in self.commands],
                                 ["inspect", "inspect"] + ([] if changed else ["ax_set"]))
                self.assertEqual(result["task"]["status"], "stale" if changed else "completed", result)

    async def test_resumed_note_creation_tracks_new_selection_until_write(self):
        for verb, redirected in product(("Make", "Create", "Write"), (False, True)):
            with self.subTest(verb=verb, redirected=redirected):
                self.setUp()
                self.s.active_app = "com.apple.Notes"
                existing = button(2, "Existing", "AXRow", selected=True)
                before = [button(1, "New Note"), existing]
                editor = button(3, "Note", "AXTextArea", focused=True)
                created = [button(4, "New Note", "AXRow", selected=True), editor]
                after_wait = [existing, editor] if redirected else created
                self.s.update_elements(before, window_id=41)
                saved = self.saved()
                saved[0].text = f'{verb} a note that says "Call Ravi"'
                self.outcomes = [(verified(evidence), controls, self.s.active_app, 41)
                                 for evidence, controls in (("Inspected", before),
                                                            ("AX new item editor focused", created),
                                                            ("Inspected", after_wait),
                                                            ("AX selection replacement matched", created))]
                self.s.router.stream_plan = AsyncMock(side_effect=[
                    ("local:fixture", [line], 1) for line in
                    ("ax_press #1", "wait 50", 'type "Call Ravi"', 'done "ok"', "complete")])
                result = await self.s.resume_task(saved, "resume")
                expected = ["inspect", "ax_press", "inspect"] + ([] if redirected else ["type"])
                self.assertEqual([c["kind"] for c in self.commands], expected)
                self.assertEqual(result["task"]["status"], "stale" if redirected else "completed", result)
                if not redirected:
                    self.assertEqual(self.commands[-1]["args"]["text"], "Call Ravi")
                    self.assertEqual(self.commands[-1]["args"]["review"], "required")

    async def test_verified_new_note_editor_cannot_be_redirected_after_wait(self):
        self.s.active_app = "com.apple.Notes"
        self.s.update_elements([button(1, "New Note")], window_id=41)
        note = button(2, "Note", "AXTextArea", focused=True)
        other = button(3, "Note", "AXTextArea", focused=True, value_preview="Existing note")
        task = await self.run_goal(
            ["ax_press #1", "wait 50", 'type "Call Ravi"'],
            [(verified("AX new item editor focused"), [note], self.s.active_app, 41),
             (verified("Inspected"), [other], self.s.active_app, 41)],
            'Make a note that says "Call Ravi"')
        self.assertEqual(task["status"], "stale")
        self.assertEqual([c["kind"] for c in self.commands], ["ax_press", "inspect"])

    async def test_wait_does_not_retarget_pending_text(self):
        changed = button(1, "Other", "AXTextArea", focused=True)
        task = await self.run_goal(["wait 50", 'type "blue"'],
                                   [(verified("Inspected"), [changed], self.s.active_app, 41)], self.saved()[0].text)
        self.assertEqual(task["status"], "stale")
        self.assertEqual([c["kind"] for c in self.commands], ["inspect"])

    async def test_focus_moved_by_first_edit_stops_adjacent_dictation(self):
        changed = button(2, "Other", "AXTextArea", focused=True)
        task = await self.run_goal(['type "blue"', 'type "green"'],
                                   [(verified("AX selection replacement matched"), [changed], self.s.active_app, 41)],
                                   self.saved()[0].text)
        self.assertEqual(task["status"], "stale")
        self.assertEqual([s["done"] for s in task["steps"]], [True, False])
        self.assertFalse(next(iter(self.s.tasks.values())).resumable)
        self.assertEqual([c["args"]["text"] for c in self.commands], ["blue"])

    async def test_resume_cannot_change_literal_or_use_unfocused_editor(self):
        for proposal in ('type "green"', 'ax_set #2 "blue"'):
            with self.subTest(proposal=proposal):
                self.setUp()
                controls = [self.editor, button(2, "Other", "AXTextField")]
                self.outcomes = [(verified("Inspected"), controls, self.s.active_app, 41)]
                self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", [proposal], 1))
                reply = await self.s.resume_task(self.saved(), "resume")
                self.assertEqual(reply["task"]["status"], "blocked")
                self.assertEqual([c["kind"] for c in self.commands], ["inspect"])

    @durable
    async def test_limits_and_notes_affinity_survive_restart(self):
        with tempfile.TemporaryDirectory() as directory:
            options = dict(owner_token=OWNER, checkpoint_db=Path(directory) / "resume.sqlite")
            server = CanopyBrainServer(**options)
            task = self.saved()[0]
            task.steps = [dict(done=False)]
            task.notes_tie = ["openai"]
            task.saw_directives = True
            task.redirected = True
            task.active_seconds = 239.5
            task.attempts = 29
            self.s.budget.max_calls = 3
            self.s.budget.calls = 1
            self.s.budget.reserve("ollama", 8, 8, model="local")
            self.assertTrue(server._pause(self.s, task))
            saved = CanopyBrainServer(**options)._resume_checkpoint(task.resume_id, False)
            self.assertEqual(saved[-1], "openai")
            self.assertTrue(saved[0].saw_directives)
            self.assertTrue(saved[0].redirected)
            self.assertEqual((saved[0].attempts, saved[0].active_seconds), (29, 239.5))
            self.assertEqual((saved[2].max_calls, saved[2].calls), (3, 2))
            self.assertEqual(saved[2].reserved_tokens, self.s.budget.reserved_tokens)
            self.assertFalse(saved[2].reservations)
            self.assertIsNone(server._resume_checkpoint(task.resume_id, True))

    @durable
    async def test_live_share_survives_restart(self):
        def reserve(budget, usd, **limit):
            return budget.reserve("openai-realtime", round(usd / 5e-6), 0, model="gpt-realtime-2.1", role="live", **limit)

        with tempfile.TemporaryDirectory() as directory:
            options = dict(owner_token=OWNER, checkpoint_db=Path(directory) / "resume.sqlite")
            task = self.saved()[0]
            task.steps = [dict(done=False)]
            before = self.s.budget
            before.max_usd = 1.0
            before.settle(reserve(before, 0.29), 58_000, 0)
            before.mark_usage_unknown(reserve(before, 0.20))
            self.assertTrue(CanopyBrainServer(**options)._pause(self.s, task))
            after = CanopyBrainServer(**options)._resume_checkpoint(task.resume_id, True)[2]
        self.assertAlmostEqual(after.committed_to("openai-realtime"), 0.49)
        self.assertAlmostEqual(after.spent_usd + after.reserved_usd, 0.49)
        with self.assertRaises(BudgetExceededError):
            reserve(after, 0.062288, vendor_limit_usd=0.5)

    @durable
    async def test_disk_failure_never_falls_back_to_another_grant(self):
        with tempfile.TemporaryDirectory() as directory:
            server = CanopyBrainServer(owner_token=OWNER, checkpoint_db=Path(directory) / "resume.sqlite")
            task = self.saved()[0]
            task.steps = [dict(done=False)]
            with patch.object(server.checkpoints, "save", side_effect=sqlite3.OperationalError):
                self.assertFalse(server._pause(self.s, task))
            self.assertFalse(server.paused)
            self.assertTrue(server._pause(self.s, task))
            with patch.object(server.checkpoints, "discard", side_effect=sqlite3.OperationalError):
                server._revoke_checkpoint(task.resume_id)
            self.assertIsNone(server._resume_checkpoint(task.resume_id, True))
            server._revoke_checkpoint(task.resume_id)
            self.assertIsNone(server.checkpoints.take(task.resume_id, True))
