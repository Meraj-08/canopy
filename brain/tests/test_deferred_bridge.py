"""Authenticated local WebSocket, synthetic AX, scripted planner and fake effect."""
import asyncio
from dataclasses import replace
import time
import unittest
from unittest.mock import AsyncMock, Mock, patch
from uuid import uuid4

import websockets

from canopy_brain.deferred import NativeContext
from canopy_brain.protocol import AXElement, Envelope, make_owner_proof
from canopy_brain.providers import ProviderSpec
from canopy_brain.safety import DispatchPermit, PermitIssuer
from canopy_brain.server import CanopyBrainServer


class Owner:
    def __init__(self):
        self.context = NativeContext(str(uuid4()), "type", True, 1, None, None, b"fixture")
        self.bound = self.released = None
        self.waits = asyncio.Queue()
        self.questions = asyncio.Queue()

    def current(self):
        return self.context

    def bind(self, binding):
        assert self.bound is None
        self.bound = binding

    def consume_deferred(self, binding):
        released, self.released = self.released, None
        return released == binding

    def waiting(self, step):
        self.waits.put_nowait(step)

    def ask(self, question):
        self.questions.put_nowait(question)


class BridgeTests(unittest.IsolatedAsyncioTestCase):
    async def connect(self, *, inject=True, **native):
        token, nonce = str(uuid4()), str(uuid4())
        self.verifier = PermitIssuer(secret=token.encode())
        server = CanopyBrainServer(owner_token=token, local_only=True,
                                   providers=[ProviderSpec("ollama", "fixture")])
        listener = await self.enterAsyncContext(websockets.serve(server.handle_connection, "127.0.0.1", 0))
        port = listener.sockets[0].getsockname()[1]
        self.ws = await self.enterAsyncContext(websockets.connect(f"ws://127.0.0.1:{port}"))
        self.sid = None
        await self.post("session.create", owner_nonce=nonce, owner_proof=make_owner_proof(token, nonce),
                        mode="drive", drive_consent=True, confirmations=True, deferred_owner=True,
                        capabilities=["task.started", "capture.invalidation", "act.general.v1", "deferred"])
        created = await self.read("session.created")
        self.assertNotIn("deferred", created.data["capabilities"])
        self.sid = created.session
        self.s = server.sessions[self.sid]
        self.owner = Owner()
        self.owner.context = replace(self.owner.context, **native)
        self.assertIsNone(self.s._deferred_owner)
        if inject:
            self.s._deferred_owner = self.owner
        self.plan = self.s.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", [line], 1) for line in ('type "fixture"', 'done "finished"', 'complete')])
        self.issue = self.s.permits.issue = Mock(wraps=self.s.permits.issue)
        self.ax = dict(active_app="com.apple.finder", window_id=41, display_id=1, capture_generation=2,
                       scan_status="complete", scope_id=str(uuid4()),
                       elements=[AXElement(1, "AXTextField", "Draft", (1, 2, 3, 4), focused=True).safe_summary()])
        await self.post("ax.elements", **self.ax)
        await self.post("input.text.append", text="Write a reply", deferred_owner=True)
        await self.read("task.started")
        self.first = (await self.read("action.execute")).data
        self.task, = self.s.tasks.values()
        self.assertEqual(self.first["kind"], "type")

    async def post(self, kind, **data):
        await self.ws.send(Envelope(kind, data, session=self.sid).to_json())

    async def read(self, expected):
        while True:
            event = Envelope.from_json(await asyncio.wait_for(self.ws.recv(), 2))
            if event.type != "budget.update":
                self.assertEqual(event.type, expected, event.data)
                return event

    async def defer(self, **changes):
        b = self.owner.bound
        self.owner.released = b
        data = dict(cmd_id=self.first["cmd_id"], permit_id=self.first["permit"]["permit_id"],
                    question_id=b.question if b else "fake", ok=False, verified=False, approved=False,
                    retryable=False, partial_change=False, dispatch_certainty="not_sent", decision="deferred")
        await self.post("action.result", **{**data, **changes})

    async def ask(self):
        step = await asyncio.wait_for(self.owner.waits.get(), 1)
        self.assertIsNone(self.s.desktop.pending)
        self.assertIsNone(self.s.pending_effect)
        self.assertFalse(step.answer(self.owner.bound.question, "yes"))
        refresh = step.continue_review(self.owner.bound)
        self.assertIsNotNone(refresh)
        self.assertIsNone(step.continue_review(self.owner.bound))
        await self.post("ax.elements", **self.ax, cmd_id=refresh)
        question = await asyncio.wait_for(self.owner.questions.get(), 1)
        self.assertNotEqual(question, self.owner.bound.question)
        self.assertEqual(self.issue.call_count, 1)
        return step, question

    async def test_wait_continue_then_fresh_yes(self):
        await self.connect()
        await self.post("ax.elements", **self.ax, cmd_id=self.first["cmd_id"])
        await self.defer()
        step, first = await self.ask()
        self.assertEqual([r.status.value for r in self.s.journal.recent()], ["not_sent"])
        self.assertTrue(step.answer(first, "wait"))
        self.assertFalse(step.answer(first, "yes"))
        step, fresh = await self.ask()
        self.assertNotEqual(fresh, first)
        self.assertFalse(step.answer(first, "yes"))
        self.assertTrue(step.answer(fresh, "yes"))
        self.assertFalse(step.answer(fresh, "yes"))
        wire = (await self.read("action.execute")).data
        self.assertEqual(self.issue.call_count, 2)
        self.assertEqual(self.plan.await_count, 1)
        self.assertEqual(wire["args"], self.first["args"])
        self.assertEqual(wire["args"]["review"], "required")
        self.assertNotEqual(wire["permit"]["permit_id"], self.first["permit"]["permit_id"])
        self.assertIs(self.s.tasks[self.task.task_id], self.task)
        self.assertFalse(self.task.resumed)
        self.assertFalse(self.s.permits.consume(step.original)[0])
        self.assertTrue(step.take_commit(wire))
        self.assertFalse(step.take_commit(wire))
        await self.post("ax.elements", **self.ax, cmd_id=wire["cmd_id"])
        await self.post("action.result", cmd_id=wire["cmd_id"], ok=True, verified=True,
                        evidence="AX selection replacement matched", dispatch_certainty="observed_effect")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual([r.status.value for r in self.s.journal.recent()], ["verified", "not_sent"])
        self.assertEqual((task["commands_dispatched"], task["commands_verified"]), (2, 1), task)
        self.assertIsNone(self.s._deferred_step)

    async def test_second_continue_preserves_remaining_time_and_retires_old_ids(self):
        await self.connect()
        await self.defer()
        # Advance only the approval clock, leaving socket and event-loop timers alone.
        with patch("canopy_brain.deferred.time") as clock:
            clock.monotonic.return_value = 100
            step, first = await self.ask()
            original_refresh = step.refresh
            self.assertEqual(step.deadline, 110)
            clock.monotonic.return_value = 104
            self.assertTrue(step.answer(first, "wait"))
            self.assertIsNone(step.deadline)
            clock.monotonic.return_value = 200
            again, fresh = await self.ask()
            self.assertIs(again, step)
            self.assertNotEqual(step.refresh, original_refresh)
            self.assertNotEqual(fresh, first)
            self.assertEqual(step.deadline, 206)
            self.assertFalse(step.answer(first, "yes"))
            self.assertFalse(step.answer(self.owner.bound.question, "yes"))
            self.assertEqual(step.phase, "asking")
            self.assertIsNone(self.s.desktop.pending)
            self.assertFalse(step.committed)
            clock.monotonic.return_value = 206
            self.assertFalse(step.answer(fresh, "yes"))
        await self.assert_no_retry()

    async def test_brain_only_veto_after_fresh_command_is_ready(self):
        await self.connect()
        await self.defer()
        step, question = await self.ask()
        self.assertTrue(step.answer(question, "yes"))
        wire = (await self.read("action.execute")).data
        self.assertEqual(wire, step.wire)
        self.assertTrue(step.current())
        self.assertEqual(step.phase, "sent")
        # Simulate the paired launcher's remote veto with local facts unchanged.
        self.s.invalidate_observation()
        self.assertEqual(self.owner.current(), step.context)
        self.assertFalse(step.take_commit(wire))
        self.assertFalse(step.take_commit(wire))
        self.assertFalse(step.committed)
        await self.post("action.result", cmd_id=wire["cmd_id"], ok=False, verified=False,
                        partial_change=False, retryable=False, dispatch_certainty="not_sent")
        await self.read("task.updated")
        self.assertEqual([r.status.value for r in self.s.journal.recent()], ["not_sent", "not_sent"])
        self.assertFalse(step.answer(question, "yes"))
        self.assertEqual(self.issue.call_count, 2)
        self.assertEqual(self.plan.await_count, 1)

    async def assert_no_retry(self):
        task = (await self.read("task.updated")).data["task"]
        self.assertNotEqual(task["status"], "completed")
        self.assertEqual(self.issue.call_count, 1)
        self.assertEqual(self.plan.await_count, 1)
        self.assertTrue(self.owner.waits.empty())
        self.assertIsNone(self.s._deferred_step)

    async def test_no_capability_or_payload_opt_in(self):
        await self.connect(inject=False)
        self.assertIsNone(self.owner.bound)
        await self.defer(deferred_owner=True)
        await self.assert_no_retry()

    async def test_legacy_decline_even_with_wait_message(self):
        await self.connect()
        await self.post("action.result", cmd_id=self.first["cmd_id"], ok=False, verified=False,
                        message="Wait", retryable=False, dispatch_certainty="not_sent")
        await self.assert_no_retry()
        self.assertIsNone(self.s.pending_effect)

    async def test_first_decline_cannot_be_replaced_by_same_id_wait(self):
        await self.connect()
        await self.defer(decision="declined")
        await self.defer()
        messages = [Envelope.from_json(await asyncio.wait_for(self.ws.recv(), 1)) for _ in range(3)]
        self.assertCountEqual([e.type for e in messages], ["error", "budget.update", "task.updated"])
        self.assertTrue(self.owner.waits.empty())
        self.assertEqual(self.issue.call_count, 1)

    async def test_wrong_command_cannot_settle(self):
        await self.connect()
        await self.defer(cmd_id="unrelated")
        await self.read("error")
        self.assertFalse(self.s.desktop.pending[1].done())
        await self.defer(decision="declined")
        await self.assert_no_retry()

    async def test_uncertainty_and_wrong_owner_keep_fence(self):
        for change in (dict(approved=True), dict(edit_stamp="stamp"), dict(evidence="changed"), dict(app_response_ms=1),
                       dict(verified=True), dict(ok=True), dict(partial_change=True), dict(retryable=True),
                       dict(change_observed=True), dict(dispatch_certainty="possibly_sent"),
                       dict(question_id="foreign"), dict(permit_id="foreign")):
            with self.subTest(change=change):
                await self.connect()
                await self.defer(**change)
                await self.assert_no_retry()
                self.assertIsNotNone(self.s.pending_effect)
                await self.ws.close()

    async def test_native_cleanup_required(self):
        await self.connect()
        self.owner.consume_deferred = lambda binding: False
        await self.defer()
        await self.assert_no_retry()

    async def test_journal_cleanup_failure_blocks_wait(self):
        await self.connect()
        self.s._record_effect = Mock(return_value=False)
        await self.defer()
        await self.assert_no_retry()
        self.assertIsNotNone(self.s.pending_effect)

    async def test_stop_while_waiting(self):
        await self.connect()
        await self.defer()
        step = await asyncio.wait_for(self.owner.waits.get(), 1)
        await self.post("live.stop")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        await self.read("live.state")
        self.assertIsNone(step.continue_review(self.owner.bound))
        self.assertEqual(self.issue.call_count, 1)

    async def test_changed_window_on_refresh(self):
        await self.connect()
        await self.defer()
        step = await asyncio.wait_for(self.owner.waits.get(), 1)
        refresh = step.continue_review(self.owner.bound)
        await self.post("ax.elements", **dict(self.ax, cmd_id=refresh, window_id=42))
        await self.assert_no_retry()
        self.assertTrue(self.owner.questions.empty())

    async def test_expiry_and_context_drift_before_authorization(self):
        for case in ("expire", "identity", "privacy", "task", "owner", "after_yes"):
            with self.subTest(case=case):
                await self.connect()
                await self.defer()
                step, question = await self.ask()
                if case == "expire":
                    step.deadline = 0
                elif case == "identity":
                    self.owner.context = replace(self.owner.context, identity="other")
                elif case == "privacy":
                    self.owner.context = replace(self.owner.context, nonprivate=False)
                elif case == "task":
                    self.task.status = "stopped"
                elif case == "owner":
                    self.s._deferred_owner = Owner()
                else:
                    self.assertTrue(step.answer(question, "yes"))
                    self.s.observation_invalidated.set()
                self.assertFalse(step.answer(question, "yes"))
                await self.assert_no_retry()
                await self.ws.close()

    async def test_final_validation_after_pacing_and_replay(self):
        for case in ("revision", "invalid", "socket_invalidation", "stopped", "identity",
                     "expiry", "action", "grant", "uncertain"):
            with self.subTest(case=case):
                await self.connect()
                await self.defer()
                step, question = await self.ask()
                self.assertTrue(step.answer(question, "yes"))
                wire = (await self.read("action.execute")).data
                if case == "revision":
                    self.s.update_elements(list(self.s.elements.values()), window_id=41, display_id=1,
                                           capture_generation=2)
                elif case == "socket_invalidation":
                    await self.post("ax.invalidated")
                    await asyncio.wait_for(self.s.observation_invalidated.wait(), 1)
                elif case == "invalid":
                    self.s.observation_invalidated.set()
                elif case == "stopped":
                    self.task.status = "stopped"
                elif case == "identity":
                    self.owner.context = replace(self.owner.context, identity="other")
                elif case == "expiry":
                    step.deadline = 0
                elif case == "action":
                    wire = dict(wire, args={"text": "another", "review": "required"})
                elif case == "grant":
                    self.s.permits.revoke_session(self.sid)
                else:
                    self.s.desktop.unresolved_command = "another"
                self.assertFalse(step.take_commit(wire))
                self.assertFalse(step.take_commit(step.wire))
                await self.post("action.result", cmd_id=wire["cmd_id"], ok=True, verified=True,
                                evidence="AX selection replacement matched", dispatch_certainty="observed_effect")
                await self.read("task.updated")
                self.assertIsNotNone(self.s.pending_effect)
                self.assertEqual(self.issue.call_count, 2)
                self.assertEqual(self.plan.await_count, 1)
                await self.ws.close()

    async def test_untimed_replacement_needs_new_answer_after_wait(self):
        await self.connect(kind="replace", before=b"old", card_before=b"old", untimed=True)
        await self.defer()
        step, first = await self.ask()
        self.assertIsNone(step.deadline)
        self.assertTrue(step.answer(first, "wait"))
        self.assertFalse(step.answer(first, "yes"))
        step, second = await self.ask()
        self.owner.context = replace(self.owner.context, before=b"new", card_before=b"new")
        self.assertFalse(step.answer(second, "yes"))
        await self.assert_no_retry()

    async def test_disconnect_with_question_retires_answer(self):
        await self.connect()
        await self.defer()
        step, question = await self.ask()
        await self.ws.close()
        await asyncio.wait({step.worker}, timeout=1)
        self.assertTrue(step.worker.done())
        self.assertIsNone(self.s._deferred_step)
        self.assertFalse(step.answer(question, "yes"))
        self.assertFalse(self.task.resumable)
        self.assertEqual(self.issue.call_count, 1)

    async def test_foreign_session_cannot_settle_or_release_pending_command(self):
        await self.connect()
        session = self.sid
        self.sid = str(uuid4())
        await self.defer()
        self.sid = session
        await self.read("error")
        self.assertFalse(self.s.desktop.pending[1].done())
        await self.defer(decision="declined")
        await self.assert_no_retry()

    async def test_drift_in_original_tagged_observation_prevents_wait(self):
        await self.connect()
        await self.post("ax.elements", **dict(self.ax, cmd_id=self.first["cmd_id"], window_id=42))
        await self.defer()
        await self.assert_no_retry()

    async def test_wrong_binding_cannot_request_refresh_and_old_nonce_cannot_answer(self):
        await self.connect()
        await self.defer()
        step = await asyncio.wait_for(self.owner.waits.get(), 1)
        self.assertIsNone(step.continue_review(replace(self.owner.bound, task="another")))
        refresh = step.continue_review(self.owner.bound)
        await self.post("ax.elements", **self.ax, cmd_id=self.first["cmd_id"])
        await self.read("error")
        self.assertTrue(self.owner.questions.empty())
        await self.post("ax.elements", **self.ax, cmd_id=refresh)
        question = await asyncio.wait_for(self.owner.questions.get(), 1)
        self.assertFalse(step.answer(refresh, "yes"))
        self.assertFalse(step.answer(question, "no"))
        self.assertFalse(step.answer(question, "yes"))
        await self.assert_no_retry()

    async def stop_worker(self, step):
        await self.post("live.stop")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        await self.read("live.state")
        await asyncio.wait({step.worker}, timeout=1)
        self.assertTrue(step.worker.done())
        self.assertIsNone(self.s._deferred_step)

    async def test_stop_after_continue_rejects_outstanding_refresh(self):
        await self.connect()
        await self.defer()
        step = await asyncio.wait_for(self.owner.waits.get(), 1)
        nonce = step.continue_review(self.owner.bound)
        self.assertIsNotNone(nonce)
        await self.stop_worker(step)
        revision = self.s.observation_id
        await self.post("ax.elements", **self.ax, cmd_id=nonce)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertEqual(self.s.observation_id, revision)
        self.assertTrue(self.owner.questions.empty())
        self.assertIsNone(step.continue_review(self.owner.bound))
        self.assertIsNone(self.s.desktop.pending)
        self.assertEqual(self.issue.call_count, 1)
        self.assertEqual(self.plan.await_count, 1)
        self.assertEqual([r.status.value for r in self.s.journal.recent()], ["not_sent"])

    async def test_late_success_after_fresh_send_stop_keeps_uncertainty(self):
        await self.connect()
        await self.defer()
        step, question = await self.ask()
        self.assertTrue(step.answer(question, "yes"))
        wire = (await self.read("action.execute")).data
        await self.stop_worker(step)
        effect = self.s.pending_effect
        journal = self.s.journal.recent()
        self.assertEqual(effect.command_id, wire["cmd_id"])
        self.assertTrue(effect.interrupted)
        self.assertEqual([r.status.value for r in journal], ["uncertain", "not_sent"])
        await self.post("action.result", cmd_id=wire["cmd_id"], ok=True, verified=True,
                        evidence="AX selection replacement matched", dispatch_certainty="observed_effect")
        self.assertEqual((await self.read("error")).data["code"], "unexpected_result")
        self.assertIs(self.s.pending_effect, effect)
        self.assertTrue(self.s.pending_effect.interrupted)
        self.assertEqual(self.s.journal.recent(), journal)
        self.assertFalse(step.answer(question, "yes"))
        self.assertFalse(step.take_commit(wire))
        self.assertEqual(self.issue.call_count, 2)
        self.assertEqual(self.plan.await_count, 1)

    async def test_socket_stop_after_fresh_send_vetoes_commit(self):
        await self.connect()
        await self.defer()
        step, question = await self.ask()
        self.assertTrue(step.answer(question, "yes"))
        wire = (await self.read("action.execute")).data
        self.assertEqual(self.s.desktop.pending[0], wire["cmd_id"])
        await self.stop_worker(step)
        self.assertFalse(step.take_commit(wire))
        self.assertFalse(step.take_commit(wire))
        self.assertEqual(self.issue.call_count, 2)
        self.assertEqual(self.plan.await_count, 1)
        self.assertEqual(self.s.pending_effect.command_id, wire["cmd_id"])

    async def test_fresh_refusal_after_commit_cannot_release_write_fence(self):
        for invalidate in (False, True):
            for extra in ({}, dict(change_observed=True, evidence="changed")):
                with self.subTest(invalidate=invalidate, extra=extra):
                    await self.connect()
                    await self.defer()
                    step, question = await self.ask()
                    self.assertTrue(step.answer(question, "yes"))
                    wire = (await self.read("action.execute")).data
                    self.assertTrue(step.take_commit(wire))
                    if invalidate:
                        await self.post("ax.invalidated")
                        await asyncio.wait_for(self.s.observation_invalidated.wait(), 1)
                    await self.post("action.result", cmd_id=wire["cmd_id"], ok=False, verified=False,
                                    partial_change=False, dispatch_certainty="not_sent", **extra)
                    await self.read("task.updated")
                    self.assertEqual([r.status.value for r in self.s.journal.recent()], ["uncertain", "not_sent"])
                    self.assertEqual(self.s.pending_effect.command_id, wire["cmd_id"])
                    self.assertFalse(step.take_commit(wire))
                    self.assertEqual(self.issue.call_count, 2)
                    self.assertEqual(self.plan.await_count, 1)
                    await self.ws.close()

    async def test_matched_stale_refresh_withdraws_and_rejects_replay(self):
        await self.connect()
        await self.defer()
        step = await asyncio.wait_for(self.owner.waits.get(), 1)
        nonce = step.continue_review(self.owner.bound)
        revision = self.s.observation_id
        await self.post("ax.elements", **dict(self.ax, cmd_id=nonce, capture_generation=1))
        self.assertEqual((await self.read("error")).data["code"], "capture_stale_generation")
        self.assertEqual(step.phase, "closed")
        await self.assert_no_retry()
        self.assertIsNone(step.continue_review(self.owner.bound))
        await self.post("ax.elements", **self.ax, cmd_id=nonce)
        self.assertEqual((await self.read("error")).data["code"], "unexpected_observation")
        self.assertEqual(self.s.observation_id, revision)
        self.assertTrue(self.owner.questions.empty())

    async def test_fresh_refusal_before_commit_requires_clean_unsent_result(self):
        for extra, status in (({}, "not_sent"), (dict(evidence="changed"), "uncertain"),
                              (dict(edit_stamp="stamp"), "uncertain"), (dict(appended_to="draft"), "uncertain")):
            with self.subTest(extra=extra):
                await self.connect()
                await self.defer()
                step, question = await self.ask()
                self.assertTrue(step.answer(question, "yes"))
                wire = (await self.read("action.execute")).data
                await self.post("action.result", cmd_id=wire["cmd_id"], ok=False, verified=False,
                                partial_change=False, dispatch_certainty="not_sent", **extra)
                await self.read("task.updated")
                self.assertEqual([r.status.value for r in self.s.journal.recent()], [status, "not_sent"])
                if status == "not_sent":
                    self.assertIsNone(self.s.pending_effect)
                else:
                    self.assertIsNotNone(self.s.pending_effect)
                    self.assertEqual(self.s.pending_effect.command_id, wire["cmd_id"])
                self.assertFalse(step.take_commit(wire))
                self.assertEqual(self.issue.call_count, 2)
                await self.ws.close()

    async def test_fresh_issue_time_stays_inside_native_review_interval(self):
        for fraction, timing in ((0.0003, "valid"), (0.0007, "valid"),
                                 (0.0003, "stale"), (0.0007, "future"),
                                 (0.0003, "at_request"), (0.0007, "at_completion"),
                                 (0.125, "at_expiry")):
            with self.subTest(fraction=fraction, timing=timing):
                await self.connect()
                await self.defer()
                step, question = await self.ask()
                # A fast local handshake can fit entirely inside one millisecond.
                issued = int(time.time()) + 1 + fraction
                requested, completed = issued - 0.0001, issued + 0.0001
                if timing == "stale":
                    requested, completed = issued + 0.0001, issued + 0.0002
                elif timing == "future":
                    requested, completed = issued - 0.0002, issued - 0.0001
                elif timing == "at_request":
                    requested = issued
                elif timing == "at_completion":
                    completed = issued
                elif timing == "at_expiry":
                    completed = issued + 35
                allowed = timing in ("valid", "at_request", "at_completion")
                self.issue.side_effect = lambda **kw: PermitIssuer.issue(self.s.permits, now=issued, **kw)
                with patch("canopy_brain.deferred.time", wraps=time) as clock:
                    clock.time.return_value = requested
                    self.assertTrue(step.answer(question, "yes"))
                    wire = (await self.read("action.execute")).data
                    clock.time.return_value = completed
                    self.assertEqual(step.take_commit(wire), allowed)
                    self.assertFalse(step.take_commit(wire))
                # ApprovalSession.complete applies these comparisons to the wire value.
                stamp = wire["permit"]["issued_at"]
                self.assertEqual(requested <= stamp <= completed < wire["permit"]["expires_at"], allowed)
                self.assertTrue(self.issue.call_args.kwargs["precise_issue_time"])
                decoded = DispatchPermit(**wire["permit"])
                self.assertEqual(decoded.expires_at, round(issued + 35, 3))
                self.assertEqual(self.verifier.action_proof(wire, decoded), wire["action_proof"])
                self.assertTrue(self.verifier.consume(decoded, now=issued)[0])
                self.assertFalse(self.verifier.consume(decoded, now=issued)[0])
                self.assertEqual(stamp, step.fresh.issued_at)
                legacy = replace(step.fresh, precise_issue_time=False).to_dict()
                self.assertEqual(legacy, dict(wire["permit"], issued_at=round(issued, 3)))
                await self.ws.close()
