"""Offline specification, not a supported approval protocol.

The Mac currently asks *inside* action.execute. The first permit and envelope
already exist at Wait. DesktopDispatch drops any extra decision on failure;
recovery ends the task and ExecutionBroker remembers a nonretryable decline.
The fixture below models the missing correlated settlement and separate fresh
question. Direct DesktopDispatch.receive bypasses socket validation and privacy
rewrites in server.py. Native facts and retirement are fixture inputs only.
It cannot authorize native input. No task.resume or document retry.
"""
import asyncio
import time
from copy import deepcopy
from dataclasses import dataclass, replace
from uuid import uuid4

from canopy_brain.commands import parse_command
from canopy_brain.protocol import Envelope
from canopy_brain.server import TaskRecord

if __package__:
    from .test_general_act import GeneralActFixture, button, refused, verified
else:
    from test_general_act import GeneralActFixture, button, refused, verified


@dataclass(frozen=True)
class NativeFacts:
    """Injected authority facts. Never derive privacy or operation from a card."""
    question: str
    turn: str
    authority: str
    revision: int = 1
    generation: int = 1
    object_id: str = "editor"
    selection: tuple = (0, 0)
    kind: str | None = "type"
    privacy: str = "nonprivate"
    count: int | None = 1
    before: bytes | None = None
    card_kind: str = "type"
    card_before: bytes | None = None
    card_after: bytes = b"fixture"
    card_private: bool = False
    label: str = "Draft"
    content: bytes = b"fixture"

    def permits_review(self):
        if (self.privacy != "nonprivate" or type(self.count) is not int or self.count != 1
                or self.card_private or self.card_kind != self.kind or self.card_after != self.content):
            return False
        if self.kind == "replace":
            return self.before is not None and self.before == self.card_before
        return self.kind == "type" and self.before is None and self.card_before is None


class DeferredStep:
    """Proposed single-step policy held by the live task, never a saved grant."""

    def __init__(self, session, task, command):
        self.session, self.task, self.command = session, task, command
        self.facts = NativeFacts(str(uuid4()), str(uuid4()), str(uuid4()))
        self.original = None
        self.accepted = None
        self.untimed = False
        self.remaining = 10
        self.owner = deepcopy(self.snapshot())
        self.phase = "new"
        self.question = None
        self.deadline = None

    def snapshot(self):
        s = self.session
        return (s.session_id, self.task.task_id, self.task.text, s.target_app, s.scope_id,
                s.active_app, s.mode, s.observed_window_id, s.observed_display_id,
                s.current_capture_binding(), s.route_digest(), self.command.to_wire(""),
                tuple(s.elements.items()), self.facts)

    def current(self, *, committing=False):
        s = self.session
        return (not asyncio.current_task().cancelling()
                and s.tasks.get(self.task.task_id) is self.task and self.task.status == "running"
                and not (self.task.resumed or self.task.redirected or s.stopped or s.scope_revoked
                         or s.capture_held or s.observation_invalidated.is_set() or s.desktop.unresolved_command)
                and (committing or not (s.pending_effect or s.desktop.pending))
                and s.safety.drive_consent and self.snapshot() == self.owner)

    async def start(self):
        if self.phase != "new" or not self.current():
            return None
        self.phase = "review"
        return await self._issue()

    async def _issue(self):
        # Force a native question on both attempts. No implied approval bit.
        return await self.session.process_command(self.command, task=self.task,
                                                  provider_name="local:fixture", repeated=True)

    def binding(self, wire):
        # Proposed wire correlation only. Exact selection/content stay local.
        f = self.facts
        return [self.session.session_id, self.task.task_id, f.question, f.generation,
                f.turn, f.authority, f.revision, wire["cmd_id"], wire["permit"]["permit_id"]]

    def settle(self, old_id, receipt, result):
        # Only the envelope accepted by DesktopDispatch.receive can be used
        # here. A message string, retryable refusal or NOT_SENT alone is not Wait.
        if self.phase != "review":
            return
        self.phase = "closed"
        accepted, self.accepted = self.accepted, None
        if (accepted is None or receipt is None or receipt.to_json() != accepted
                or self.original is None or not self.facts.permits_review()
                or self.command.kind.value != "type" or self.command.args["text"].encode() != self.facts.content):
            return
        # Never take decision or effect flags from the caller's mutable envelope.
        receipt = Envelope.from_json(accepted)
        data = receipt.data
        if (receipt.type == "action.result" and receipt.session == self.session.session_id
                and data.get("owner") == self.original
                and data.get("cmd_id") == old_id == self.original[-2] == result.get("cmd_id")
                and data.get("evidence", "") == "" and data.get("change_observed", False) is False
                and data.get("app_response_ms") is None
                and data.get("decision") == "deferred" and data.get("ok") is False
                and data.get("verified") is False and data.get("retryable") is False
                and data.get("partial_change") is False and data.get("approved") is False
                and data.get("dispatch_certainty") == result.get("dispatch_certainty") == "not_sent"
                and result.get("ok") is False and result.get("dispatched") is True and self.current()):
            self.phase = "waiting"
            self.revision = self.session.observation_id

    def ask_again(self, now):
        if self.phase != "waiting":
            return None
        if not self.current():
            self.phase = "closed"
            return None
        if self.session.observation_id <= self.revision:
            return None
        self.phase = "asking"
        self.question = uuid4()  # New response ID, never execution authority.
        self.deadline = None if self.untimed else now + self.remaining
        self.revision = self.session.observation_id
        return self.question

    async def answer(self, question, decision, now):
        if self.phase != "asking" or question != self.question:
            return None
        self.phase = "closed"  # Consume before any await, including a failed attempt.
        if (not self.current() or self.session.observation_id != self.revision
                or (self.deadline is not None and now >= self.deadline)):
            return None
        if decision == "wait":
            if self.deadline is not None:
                self.remaining = self.deadline - now
            self.deadline = self.question = None
            self.phase = "waiting"
        if decision == "yes":
            self.requested_at = time.time()
            self.phase = "issuing"
            try:
                return await self._issue()
            finally:
                self.phase = "closed"
        return None

    def take_commit(self, wire, permit, now):
        # One shot after pacing. The fresh permit was consumed on arrival.
        if self.phase != "issuing":
            return False
        self.phase = "closed"
        s = self.session
        return (self.current(committing=True) and s.observation_id == self.revision
                and s.desktop.pending is not None and s.pending_effect is not None
                and wire["cmd_id"] == s.desktop.pending[0] == s.pending_effect.command_id == permit.cmd_id
                and self.binding(wire)[:-2] == self.original[:-2]
                and permit.cmd_id != self.original[-2] and permit.permit_id != self.original[-1]
                and wire["kind"] == "type" and wire["args"] == {**self.command.args, "review": "required"}
                and permit.session_id == s.session_id and permit.target_app == s.active_app
                and permit.window_id == s.observed_window_id and permit.display_id == s.observed_display_id
                and permit.capture_generation == s.capture_generation
                and wire["action_proof"] == s.permits.action_proof(wire, permit)
                and wire["permit"] == permit.to_dict() and self.requested_at <= permit.issued_at <= now < permit.expires_at)


class DeferredApprovalTests(GeneralActFixture):
    def setUp(self):
        super().setUp()
        self.s.scope_id = "scope"
        self.observe()
        self.task = TaskRecord("live", "Type fixture", mode="drive")
        self.s.tasks[self.task.task_id] = self.task
        self.step = DeferredStep(self.s, self.task, parse_command('type "fixture"'))
        self.issued = []
        self.commits = []
        self.issue_original = self.s.permits.issue
        self.s.permits.issue = self.issue_permit
        self.raw_reply = None
        self.drop_receipt = False
        self.wrong_owner = None
        self.after_pacing = lambda: None
        self.expire_permit = False
        self.wait_reply = dict(refused("Wait"), decision="deferred", approved=False, partial_change=False)

    def observe(self, label="Draft", generation=2, window=41):
        field = button(label=label, role="AXTextField", focused=True)
        self.s.update_elements([field], window_id=window, display_id=1, capture_generation=generation)

    def issue_permit(self, **kwargs):
        permit = self.issue_original(**kwargs)
        self.issued.append(permit)
        return permit

    def counts(self):
        return len(self.issued), len(self.commands), len(self.commits)

    async def native(self, raw):
        event = Envelope.from_json(raw)
        self.assertEqual(event.type, "action.execute")
        wire = event.data
        self.commands.append(wire)
        permit = self.issued[-1]
        self.assertEqual(wire["permit"], permit.to_dict())
        self.assertEqual(permit.cmd_id, wire["cmd_id"])
        self.assertEqual(wire["args"]["review"], "required")
        self.assertEqual(wire["action_proof"], self.s.permits.action_proof(wire, permit))
        self.assertTrue(self.s.permits.consume(permit)[0])
        if len(self.commands) == 1:
            self.step.original = self.step.binding(wire)
            if self.drop_receipt:
                raise OSError("lost native reply")
            reply = {"owner": self.step.original.copy(), **self.wait_reply}
            if self.wrong_owner is not None:
                reply["owner"][self.wrong_owner] = str(uuid4())
        else:
            # Fake the Mac's separate final gate, never deliver input.
            pending = self.s.desktop.pending
            self.assertFalse(self.s.desktop.receive(self.raw_reply))
            self.assertIs(self.s.desktop.pending, pending)
            self.assertFalse(pending[1].done())
            self.step.settle(self.commands[0]["cmd_id"], self.raw_reply, {})
            self.assertEqual(self.step.phase, "issuing")
            self.assertNotEqual(wire["cmd_id"], self.raw_reply.data["cmd_id"])
            self.assertEqual(wire["args"], self.commands[0]["args"])
            await asyncio.sleep(0)  # Let a concurrent duplicate Yes race the reply.
            self.after_pacing()
            now = permit.expires_at if self.expire_permit else time.time()
            allowed = self.step.take_commit(wire, permit, now)
            self.assertFalse(self.step.take_commit(wire, permit, now))
            if not allowed:
                reply = refused("Revoked")
            else:
                self.commits.append(wire["cmd_id"])
                self.observe()
                reply = dict(verified("Fixture effect observed"), approved=True)
        data = dict(reply, cmd_id=wire["cmd_id"])
        receipt = Envelope.from_json(Envelope("action.result", data, session=event.session).to_json())
        self.assertFalse(self.s.desktop.receive(Envelope("action.result", data, session="wrong")))
        self.assertFalse(self.s.desktop.receive(Envelope("action.result", dict(data, cmd_id="old"),
                                                       session=event.session)))
        # Capture before dispatch normalization, publish only on successful correlation.
        snapshot = receipt.to_json()
        self.assertTrue(self.s.desktop.receive(receipt))
        if len(self.commands) == 1:
            self.step.accepted = snapshot
        self.assertFalse(self.s.desktop.receive(receipt))
        self.raw_reply = receipt

    async def wait(self):
        result = await self.step.start()
        self.assertEqual(self.counts(), (1, 1, 0))
        self.assertNotIn("decision", result)
        self.assertFalse(self.s.desktop.receive(self.raw_reply))
        self.step.settle(self.commands[0]["cmd_id"], self.raw_reply, result)
        return result

    async def question(self):
        await self.wait()
        self.assertIsNone(await self.step.start())
        self.assertIsNone(self.step.ask_again(0))  # No fresh observation yet.
        self.observe()
        question = self.step.ask_again(1)
        self.assertIsNotNone(question)
        self.assertIsNone(self.step.ask_again(2))
        self.assertEqual(self.counts(), (1, 1, 0))
        return question

    async def test_wait_continue_and_only_one_fresh_yes(self):
        question = await self.question()
        old = self.commands[0]
        self.assertFalse(self.s.permits.consume(self.issued[0])[0])
        self.assertIsNone(await self.step.answer(old["cmd_id"], "yes", 2))
        self.assertEqual(self.counts(), (1, 1, 0))
        results = await asyncio.gather(*(self.step.answer(question, "yes", 3) for _ in range(2)))
        self.assertEqual(sum(bool(r and r["ok"]) for r in results), 1)
        self.assertEqual(self.counts(), (2, 2, 1))
        new = self.commands[1]
        self.assertEqual(self.commits, [new["cmd_id"]])
        self.assertNotEqual(new["cmd_id"], old["cmd_id"])
        self.assertNotEqual(new["permit"]["permit_id"], old["permit"]["permit_id"])
        self.assertNotEqual(new["action_proof"], old["action_proof"])
        self.assertEqual(new["args"], old["args"])
        self.assertIs(self.s.tasks["live"], self.task)
        self.assertFalse(self.task.resumed)
        self.assertIsNone(self.s.pending_effect)

    async def test_same_id_late_wait_cannot_replace_accepted_decline(self):
        self.wait_reply["decision"] = "declined"
        result = await self.step.start()
        late = deepcopy(self.raw_reply)
        late.data["decision"] = "deferred"
        self.assertFalse(self.s.desktop.receive(late))
        self.step.settle(self.commands[0]["cmd_id"], late, result)
        self.assertEqual(self.step.phase, "closed")
        self.assertIsNone(self.step.accepted)
        self.observe()
        self.assertIsNone(self.step.ask_again(1))
        self.assertEqual(self.counts(), (1, 1, 0))

    async def test_mutating_accepted_effect_flags_cannot_create_clean_deferral(self):
        for contradiction in (dict(approved=True), dict(evidence="observed effect")):
            with self.subTest(contradiction=contradiction):
                self.setUp()
                self.wait_reply.update(contradiction)
                result = await self.step.start()
                self.raw_reply.data.update(approved=False, evidence="")
                self.step.settle(self.commands[0]["cmd_id"], self.raw_reply, result)
                self.assertEqual(self.step.phase, "closed")
                self.assertIsNone(self.step.accepted)
                self.assertEqual(self.counts(), (1, 1, 0))

    async def test_fresh_uuid_is_not_a_settlement(self):
        for mismatch in ("missing", "task", "question", "permit"):
            with self.subTest(mismatch=mismatch):
                self.setUp()
                self.wrong_owner = {"task": 1, "question": 2, "permit": -1}.get(mismatch)
                result = await self.step.start()
                old = self.commands[0]["cmd_id"]
                receipt = None if mismatch == "missing" else self.raw_reply
                self.step.settle(old, receipt, result)
                self.assertEqual(self.step.phase, "closed")
                self.step.settle(old, self.raw_reply, result)
                self.observe()
                self.assertIsNone(self.step.ask_again(1))
                self.assertIsNone(await self.step.answer(uuid4(), "yes", 2))
                self.assertEqual(self.counts(), (1, 1, 0))

    async def test_untimed_wait_locks_yes_until_continue_and_fresh_response(self):
        self.step.untimed = True
        first = await self.question()
        await self.step.answer(first, "wait", 5)
        self.assertEqual(self.step.phase, "waiting")
        self.assertIsNone(await self.step.answer(first, "yes", 60))
        self.assertIsNone(await self.step.answer(uuid4(), "yes", 61))
        self.observe()
        fresh = self.step.ask_again(100)
        self.assertIsNotNone(fresh)
        self.assertNotEqual(first, fresh)
        self.assertIsNone(await self.step.answer(first, "yes", 101))
        self.assertEqual(self.counts(), (1, 1, 0))
        self.assertTrue((await self.step.answer(fresh, "yes", 102))["ok"])
        self.assertEqual(self.counts(), (2, 2, 1))

    async def test_timed_wait_freezes_remaining_time_without_extending_a_permit(self):
        first = await self.question()
        await self.step.answer(first, "wait", 8)
        self.observe()
        fresh = self.step.ask_again(100)
        self.assertEqual(self.step.deadline, 103)
        self.assertIsNone(await self.step.answer(fresh, "yes", 103))
        self.assertEqual(self.counts(), (1, 1, 0))

    def classify(self, **facts):
        # Both operations use a typing command. Only the native owner knows
        # whether that input replaces a selection and what the card showed.
        self.step.facts = replace(self.step.facts, **facts)
        self.step.owner = deepcopy(self.step.snapshot())

    async def test_single_nonprivate_replacement_with_exact_before_bytes(self):
        self.classify(kind="replace", before=b"old", selection=(0, 3),
                      card_kind="replace", card_before=b"old")
        question = await self.question()
        self.assertTrue((await self.step.answer(question, "yes", 3))["ok"])
        self.assertEqual(self.counts(), (2, 2, 1))

    async def test_handoff_without_authoritative_single_nonprivate_action(self):
        replacement = dict(kind="replace", before=b"old", card_kind="replace", card_before=b"old")
        for facts in (dict(kind=None), dict(kind="unknown"), dict(privacy="sensitive"),
                      dict(privacy="unknown"), dict(card_private=True), dict(count=None), dict(count=2),
                      dict(kind="replace"), dict(replacement, before=None), dict(replacement, card_before=None),
                      dict(replacement, before=b"other"), dict(replacement, privacy="sensitive"),
                      dict(replacement, card_after=b"Fixture"), dict(replacement, content=b"Fixture"),
                      dict(replacement, count=2), dict(replacement, card_kind="type")):
            with self.subTest(facts=facts):
                self.setUp()
                self.classify(**facts)
                await self.wait()
                self.observe()
                self.assertIsNone(self.step.ask_again(1))
                self.assertEqual(self.counts(), (1, 1, 0))

    async def test_drift_before_issue_and_after_pacing(self):
        for operation in ({}, dict(kind="replace", before=b"old", selection=(0, 3),
                                   card_kind="replace", card_before=b"old")):
            for change in (dict(before=b"new", card_before=b"new"), dict(card_after=b"Fixture"),
                           dict(kind="unknown"), dict(turn="other"), dict(authority="other"), dict(revision=2),
                           dict(object_id="other"), dict(selection=(1, 2)), dict(privacy="sensitive"),
                           dict(generation=2), dict(content=b"different"), dict(label="Other")):
                for paced in (False, True):
                    with self.subTest(operation=operation, change=change, paced=paced):
                        self.setUp()
                        self.classify(**operation)
                        question = await self.question()

                        def invalidate():
                            self.step.facts = replace(self.step.facts, **change)

                        if paced:
                            self.after_pacing = invalidate
                        else:
                            invalidate()
                        await self.step.answer(question, "yes", 2)
                        self.assertEqual(self.counts(), (2, 2, 0) if paced else (1, 1, 0))

    async def test_fresh_permit_expired_after_pacing_cannot_commit(self):
        question = await self.question()
        self.expire_permit = True
        self.assertFalse((await self.step.answer(question, "yes", 2))["ok"])
        self.assertIsNone(await self.step.answer(question, "yes", 3))
        self.assertEqual(self.counts(), (2, 2, 0))

    async def test_uncertain_partial_or_plain_refusal_never_reopens(self):
        for change in (dict(decision=None), dict(decision="declined"), dict(decision="expired"), dict(retryable=True),
                       dict(approved=True), dict(app_response_ms=0), dict(verified=True), dict(change_observed=True),
                       dict(evidence="contradictory effect"), dict(partial_change=True), dict(dispatch_certainty=None),
                       dict(dispatch_certainty="possibly_sent"), dict(dispatch_certainty="dispatched")):
            with self.subTest(change=change):
                self.setUp()
                self.wait_reply.update(change)
                result = await self.wait()
                self.assertEqual(self.step.phase, "closed")
                self.observe()
                self.assertIsNone(self.step.ask_again(1))
                self.assertEqual(self.counts(), (1, 1, 0))
                if change.get("partial_change") or "dispatch_certainty" in change:
                    self.assertEqual(result["dispatch_certainty"], "possibly_sent")
                    self.assertIsNotNone(self.s.pending_effect)

    async def test_task_or_observation_revoked_after_send_vetoes_commit(self):
        for state in ("stopped", "completed", "waiting_confirm", "invalidated"):
            with self.subTest(state=state):
                self.setUp()
                question = await self.question()
                self.after_pacing = (self.s.observation_invalidated.set if state == "invalidated"
                                     else lambda: setattr(self.task, "status", state))
                result = await self.step.answer(question, "yes", 2)
                self.assertFalse(result["ok"])
                self.assertIsNone(await self.step.answer(question, "yes", 3))
                self.assertEqual(self.counts(), (2, 2, 0))

    async def test_identical_observation_after_send_still_invalidates_revision(self):
        question = await self.question()
        revision = self.s.observation_id
        self.after_pacing = self.observe
        result = await self.step.answer(question, "yes", 2)
        self.assertEqual(self.step.snapshot(), self.step.owner)
        self.assertEqual(self.s.observation_id, revision + 1)
        self.assertEqual(self.step.task.status, "running")
        self.assertFalse(self.s.observation_invalidated.is_set())
        self.assertFalse(result["ok"])
        self.assertIsNone(await self.step.answer(question, "yes", 3))
        self.assertEqual(self.counts(), (2, 2, 0))

    async def test_cancel_in_flight_after_send_vetoes_commit(self):
        question = await self.question()
        self.after_pacing = lambda: asyncio.current_task().cancel()
        with self.assertRaises(asyncio.CancelledError):
            await asyncio.create_task(self.step.answer(question, "yes", 2))
        self.assertIsNone(await self.step.answer(question, "yes", 3))
        self.assertEqual(self.counts(), (2, 2, 0))

    async def test_stop_after_second_send_prevents_commit_and_replay(self):
        question = await self.question()
        self.after_pacing = self.s.stop_all
        result = await self.step.answer(question, "yes", 2)
        self.assertFalse(result["ok"])
        self.assertIsNone(await self.step.answer(question, "yes", 3))
        self.assertEqual(self.counts(), (2, 2, 0))

    async def test_lost_result_keeps_the_write_fence_even_after_late_wait(self):
        self.drop_receipt = True
        result = await self.step.start()
        self.assertEqual(result["dispatch_certainty"], "possibly_sent")
        self.assertIsNotNone(self.s.pending_effect)
        old = self.commands[0]["cmd_id"]
        late = Envelope("action.result", dict(self.wait_reply, cmd_id=old), session=self.s.session_id)
        self.assertFalse(self.s.desktop.receive(late))
        self.step.settle(old, late, result)
        self.observe()
        self.assertIsNone(self.step.ask_again(1))
        self.assertEqual(self.counts(), (1, 1, 0))

    async def test_wrong_settlement_cannot_be_repaired_by_a_late_duplicate(self):
        result = await self.step.start()
        old = self.commands[0]["cmd_id"]
        self.step.settle("another-command", self.raw_reply, result)
        self.step.settle(old, self.raw_reply, result)
        self.observe()
        self.assertIsNone(self.step.ask_again(1))
        self.assertEqual(self.counts(), (1, 1, 0))

    async def test_expiry_refusal_or_wait_consumes_question(self):
        for decision, now in (("yes", 11), ("yes", 12), ("wait", 5), ("no", 5), ("continue", 5)):
            with self.subTest(decision=decision, now=now):
                self.setUp()
                question = await self.question()
                self.assertIsNone(await self.step.answer(question, decision, now))
                self.assertIsNone(await self.step.answer(question, "yes", 13))
                self.assertEqual(self.counts(), (1, 1, 0))

    async def test_stop_replacement_and_drift_before_continue_or_yes(self):
        for invalidate in (lambda: self.s.stop_all(),
                           lambda: self.s.tasks.update(live=TaskRecord("live", self.task.text, mode="drive")),
                           lambda: setattr(self.s, "scope_id", "another"),
                           lambda: self.observe(generation=3),
                           lambda: self.observe(window=99),
                           lambda: self.observe(label="Changed"),
                           lambda: setattr(self.s.desktop, "unresolved_command", "pending"),
                           lambda: setattr(self.task, "resumed", True),
                           lambda: setattr(self.task, "redirected", True)):
            for after_question in (False, True):
                with self.subTest(change=invalidate, after_question=after_question):
                    self.setUp()
                    if after_question:
                        question = await self.question()
                        invalidate()
                        self.assertIsNone(await self.step.answer(question, "yes", 2))
                    else:
                        await self.wait()
                        invalidate()
                        self.assertIsNone(self.step.ask_again(1))
                    self.assertEqual(self.counts(), (1, 1, 0))


class CurrentRecoveryTests(GeneralActFixture):
    async def test_extra_decision_field_does_not_enable_general_retry(self):
        # Characterize today's run_task boundary independently of DeferredStep.
        receipt = dict(refused("Wait"), decision="deferred", approved=False, partial_change=False)
        task = await self.run_goal(["press cmd+w", "press cmd+w"], [(receipt, [button()])],
                                   goal="Close this window")
        self.assertEqual(task["status"], "failed")
        self.assertEqual(len(self.commands), 1)
        self.assertEqual(self.commands[0]["args"]["review"], "required")
        self.assertEqual(len(self.prompts), 1)
        self.assertIsNone(self.s.pending_effect)
