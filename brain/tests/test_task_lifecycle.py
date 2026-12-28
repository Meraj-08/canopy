"""Synthetic owner snapshots only. No server, journal database or native calls."""
from concurrent.futures import ThreadPoolExecutor
from threading import Event
from unittest.mock import patch
from dataclasses import replace
import json
import unittest
from uuid import UUID

from canopy_brain.capability_registry import discover
from canopy_brain.realtime.live_contract import LiveScope
from canopy_brain.task_correction import Correction, Decision, Edit, Intent, Outstanding
from canopy_brain.task_lifecycle import Evidence, OwnerSnapshot, TaskLifecycle
from canopy_brain.task_plan import ConstraintKind, TaskPlan
from canopy_brain.task_references import ReferenceEvidence

SCOPE = LiveScope("example.editor", 1, "task", "local", 1, "offline")
HANDLE = UUID(int=1)
WAIT = Correction("task", 1, "Wait", intent=Intent.PAUSE)
CONTINUE = Correction("task", 1, "Continue", intent=Intent.CONTINUE)
STOP = Correction("task", 1, "Stop", intent=Intent.STOP)
EDIT = Correction("task", 1, "use blue", (Edit(ConstraintKind.PREFERENCE, "red", "blue"),))


class LifecycleTests(unittest.TestCase):
    def setUp(self):
        plan = TaskPlan.parse("chart red title", json.dumps([
            [["preference", "red"]],
            [["observation", "chart", []], ["control", "red", [1]], ["text", "title", [2]]],
        ]))
        row = dict(action="inspect", evidence="observed", evidence_source="ax_readback")
        self.plan = plan.observe(1, [row], "chart", cmd_id="chart")
        self.state = OwnerSnapshot(self.plan, SCOPE, 1, (), 1)
        self.now = 0
        self.retired = []
        self.calls = []
        self.proof = ReferenceEvidence((HANDLE,), True, True)
        self.life = self.create()
        self.assertTrue(self.life.remember("chart", HANDLE))

    def create(self):
        return TaskLifecycle(SCOPE, self.plan, snapshot=lambda: self.state,
                             retire_approvals=lambda: self.retired.append(True),
                             revalidate=self.check, clock=lambda: self.now)

    def check(self, *args):
        self.calls.append(args)
        return self.proof

    def ticket(self):
        ticket = self.life.begin(2)
        self.assertIsNotNone(ticket)
        return ticket

    def inspect(self):
        advice, check = self.life.interrupt(CONTINUE)
        self.assertEqual(advice.decision, Decision.RECHECK)
        self.assertIs(advice.proposal, self.plan)
        self.assertIsNotNone(check)
        return Evidence(check, True, True, True)

    def frozen(self):
        self.assertIsNone(self.life.begin(2))
        self.assertIsNone(self.life.resolve("chart"))
        self.assertFalse(self.life.remember("chart", UUID(int=2)))

    def test_wait_and_one_shot_continue(self):
        old = self.ticket()
        self.life.prepare(old)
        advice, check = self.life.interrupt(WAIT)
        self.assertEqual(advice.decision, Decision.PAUSE)
        self.assertIsNone(check)
        self.frozen()
        first = self.inspect()
        current = self.inspect()
        self.assertFalse(self.life.checked(first))
        self.assertFalse(self.life.checked(replace(current, inspection=replace(current.inspection))))
        self.frozen()
        self.assertEqual(len(self.calls), 1)
        self.assertTrue(self.life.checked(current))
        self.assertFalse(self.life.checked(current))
        self.assertEqual(len(self.retired), 3)
        self.assertEqual(self.life.resolve("chart"), HANDLE)
        self.assertEqual(len(self.calls), 2)
        self.assertEqual(self.life.take(old), ())
        new = self.ticket()
        self.life.prepare(new)
        self.assertEqual([hint.node for hint in self.life.take(new)], [3])
        self.assertEqual(self.life.take(new), ())

    def test_unbound_journal_and_native_fences_then_late_mail(self):
        mail = Outstanding("mail.send", None, None)
        drawing = Outstanding("draw.box", None, None)
        native = Outstanding("native-stopped-write", None, None)
        self.life.interrupt(WAIT)
        for effects in ((mail, drawing, native), (drawing, native), (native,)):
            self.state = replace(self.state, outstanding=effects)
            advice, check = self.life.interrupt(CONTINUE)
            self.assertEqual(advice.decision, Decision.RECONCILE)
            self.assertEqual(advice.outstanding, effects)
            self.assertIsNone(check)
            self.frozen()
        self.state = replace(self.state, outstanding=(), receipt_count=2)
        advice, check = self.life.interrupt(CONTINUE)
        self.assertEqual(advice.decision, Decision.INSPECT)
        self.assertIsNone(check)
        self.frozen()

    def test_changed_owner_during_inspection(self):
        for changes in (dict(outstanding=(Outstanding("mail.send", None, None),)),
                        dict(receipt_count=2), dict(epoch=3)):
            current = self.inspect()
            before = self.state
            self.state = replace(before, **changes)
            self.assertFalse(self.life.checked(current))
            self.state = before
            self.assertFalse(self.life.checked(current))
            self.frozen()

    def test_negative_checks_and_expiry(self):
        for changes in (dict(target_matches=1), dict(app_permission=False)):
            current = self.inspect()
            self.assertFalse(self.life.checked(replace(current, **changes)))
            self.assertFalse(self.life.checked(current))
            self.frozen()
        self.now = 120
        self.assertTrue(self.life.checked(self.inspect()))
        self.now = 119  # Even before the next lookup the dormant graph was purged.
        self.assertIsNone(self.life.resolve("chart"))

    def test_stale_request_does_not_retire_or_invalidate(self):
        ticket = self.ticket()
        self.life.prepare(ticket)
        for request in (replace(STOP, task_id="other"), replace(WAIT, task_id="other"), replace(CONTINUE, plan_revision=0),
                        replace(EDIT, plan_revision=True)):
            self.assertEqual(self.life.interrupt(request)[0].decision, Decision.STALE)
        self.assertFalse(self.retired)
        self.assertTrue(self.life.take(ticket))
        self.assertEqual(self.life.resolve("chart"), HANDLE)

    def test_edit_only_proposes_and_retires_binding(self):
        ticket = self.ticket()
        self.life.prepare(ticket)
        advice, check = self.life.interrupt(EDIT)
        self.assertEqual(advice.proposal.goal, "chart blue title")
        self.assertEqual(advice.proposal.plan_revision, 2)
        self.assertIsNone(check)
        self.assertIs(self.state.plan, self.plan)
        self.assertEqual(self.retired, [True])
        self.assertEqual(self.life.take(ticket), ())
        self.assertEqual(self.life.interrupt(CONTINUE)[0].decision, Decision.STALE)
        self.frozen()

        original = self.plan.results[0]
        self.plan = advice.proposal
        self.state = replace(self.state, plan=self.plan)
        successor = self.create()
        self.assertIs(self.plan.results[0], original)
        self.assertFalse(successor.remember("chart", HANDLE))
        self.assertIsNone(successor.resolve("chart"))

    def test_ambiguous_edit_purges_dormant_graph(self):
        current = self.inspect()
        advice, _ = self.life.interrupt(replace(EDIT, edits=()))
        self.assertEqual(advice.decision, Decision.CLARIFY)
        self.assertFalse(self.life.checked(current))
        self.frozen()

    def test_stop_and_revocation_are_terminal(self):
        for stop in (True, False):
            self.life = self.create()
            self.assertTrue(self.life.remember("chart", HANDLE))
            current = self.inspect()
            if stop:
                self.assertEqual(self.life.interrupt(STOP)[0].decision, Decision.STOP)
            else:
                self.assertFalse(self.life.checked(replace(current, provider_consent=False)))
            self.assertFalse(self.life.checked(current))
            self.assertIsNone(self.life.interrupt(CONTINUE)[1])
            self.frozen()

    def test_reference_consent_loss_closes_preparation_too(self):
        ticket = self.ticket()
        self.life.prepare(ticket)
        self.proof = replace(self.proof, provider_consent=False)
        self.assertIsNone(self.life.resolve("chart"))
        self.assertEqual(self.life.take(ticket), ())
        self.assertIsNone(self.life.interrupt(CONTINUE)[1])
        self.frozen()

    def test_interrupted_registration_preserves_only_valid_prior_bindings(self):
        second = UUID(int=2)
        rows = [dict(action="inspect", evidence="observed", evidence_source="ax_readback")] * 2
        plan = TaskPlan.parse("chart", json.dumps([[], [
            ["observation", "chart", []], ["observation", "chart", []], ["observation", "chart", []],
        ]]))
        plan = plan.observe(1, rows[:1], "chart", cmd_id="chart").observe(2, rows, "chart", cmd_id="copy")
        state = OwnerSnapshot(plan, SCOPE, 1, (), 2)
        for blocked, outcome in (("copy", "valid"), ("chart", "valid"), ("copy", "mismatch"), ("copy", "stop")):
            with self.subTest(blocked=blocked, outcome=outcome):
                started, release = Event(), Event()
                calls = []

                def check(cmd, handle, *_):
                    calls.append(cmd)
                    if len(calls) > 1 and cmd == blocked and not started.is_set():
                        started.set()
                        self.assertTrue(release.wait(5))
                        if outcome == "mismatch":
                            return ReferenceEvidence((HANDLE,), True, True)
                    return ReferenceEvidence((handle,), True, True)

                life = TaskLifecycle(SCOPE, plan, snapshot=lambda: state, retire_approvals=lambda: None,
                                     revalidate=check, clock=lambda: self.now)
                self.assertTrue(life.remember("chart", HANDLE))
                with ThreadPoolExecutor(1) as pool:
                    pending = pool.submit(life.remember, "copy", second, parent="chart")
                    try:
                        self.assertTrue(started.wait(5))
                        life.interrupt(WAIT)
                        self.assertIsNone(life.resolve("chart"))
                        _, inspection = life.interrupt(CONTINUE)
                        self.assertTrue(life.checked(Evidence(inspection, True, True, True)))
                        if outcome == "stop":
                            life.interrupt(STOP)
                    finally:
                        release.set()
                    self.assertFalse(pending.result())
                self.assertEqual(calls, ["chart", "chart"] + (["copy"] if blocked == "copy" else []))
                before = len(calls)
                self.assertIsNone(life.resolve("copy"))
                self.assertEqual(len(calls), before)
                if outcome == "valid":
                    self.assertEqual(life.resolve("chart"), HANDLE)
                    self.assertEqual(calls[before:], ["chart"])
                    self.assertTrue(life.remember("copy", second, parent="chart"))
                else:
                    self.assertIsNone(life.resolve("chart"))
                    self.assertEqual(len(calls), before)

    def test_stop_or_wait_during_reference_lookup(self):
        for request, mismatch in ((STOP, False), (EDIT, False), (WAIT, False), (WAIT, True)):
            self.now = 0
            started, release = Event(), Event()

            def check(*args):
                if self.calls:
                    started.set()
                    self.assertTrue(release.wait(5))
                    if mismatch and len(self.calls) == 1:
                        self.calls.append(args)
                        return replace(self.proof, matches=(UUID(int=2),))
                return self.check(*args)

            self.calls.clear()
            life = TaskLifecycle(SCOPE, self.plan, snapshot=lambda: self.state,
                                 retire_approvals=lambda: None, revalidate=check, clock=lambda: self.now)
            self.assertTrue(life.remember("chart", HANDLE))
            with ThreadPoolExecutor(1) as pool:
                lookup = pool.submit(life.resolve, "chart")
                try:
                    self.assertTrue(started.wait(5))
                    self.assertIsNone(life.resolve("chart"))
                    self.now = 60
                    life.interrupt(request)
                    if request == WAIT:
                        _, pending = life.interrupt(CONTINUE)
                        self.assertTrue(life.checked(Evidence(pending, True, True, True)))
                finally:
                    release.set()
                self.assertIsNone(lookup.result())
            self.now = 119
            if request == WAIT and not mismatch:
                self.assertEqual(life.resolve("chart"), HANDLE)
                self.assertEqual(len(self.calls), 3)
                self.now = 120
                self.assertIsNone(life.resolve("chart"))
            else:
                self.assertIsNone(life.resolve("chart"))
                self.assertEqual(len(self.calls), 2)

    def test_late_lookup_after_fresh_continue_lookup(self):
        for revoked, expired in ((False, False), (True, False), (False, True)):
            started, release = Event(), Event()
            self.now = 0
            self.calls.clear()

            def check(*args):
                proof = self.check(*args)
                if len(self.calls) == 2:
                    started.set()
                    self.assertTrue(release.wait(5))
                    return replace(proof, provider_consent=not revoked)
                return proof

            life = TaskLifecycle(SCOPE, self.plan, snapshot=lambda: self.state,
                                 retire_approvals=lambda: None, revalidate=check, clock=lambda: self.now)
            self.assertTrue(life.remember("chart", HANDLE))
            with ThreadPoolExecutor(1) as pool:
                old = pool.submit(life.resolve, "chart")
                try:
                    self.assertTrue(started.wait(5))
                    life.interrupt(WAIT)
                    self.now = 120 if expired else 119
                    _, pending = life.interrupt(CONTINUE)
                    self.assertTrue(life.checked(Evidence(pending, True, True, True)))
                    self.assertEqual(life.resolve("chart"), None if expired else HANDLE)
                    self.assertEqual(len(self.calls), 2 if expired else 3)
                finally:
                    release.set()
                self.assertIsNone(old.result())
            if revoked:
                self.assertIsNone(life.begin(2))
                self.assertIsNone(life.interrupt(CONTINUE)[1])
            self.assertEqual(life.resolve("chart"), None if revoked or expired else HANDLE)

    def test_late_registry_discovery_cannot_replace_successor(self):
        started, release = Event(), Event()

        def delayed():
            started.set()
            self.assertTrue(release.wait(5))
            return discover()

        old = self.ticket()
        with ThreadPoolExecutor(1) as pool:
            with patch("canopy_brain.task_preparation.discover", delayed):
                worker = pool.submit(self.life.prepare, old)
                self.assertTrue(started.wait(5))
            try:
                self.life.interrupt(WAIT)
                self.assertTrue(self.life.checked(self.inspect()))
                new = self.ticket()
                self.life.prepare(new)
            finally:
                release.set()
            worker.result()
        self.assertEqual(self.life.take(old), ())
        self.assertTrue(self.life.take(new))

    def test_replacement_and_sharing_changes_close_binding(self):
        for changes in (dict(plan=replace(self.plan)),
                        dict(scope=replace(SCOPE, provider="other")),
                        dict(scope=replace(SCOPE, scope_id="other"))):
            before = self.state
            self.life = self.create()
            current = self.inspect()
            self.state = replace(before, **changes)
            self.assertFalse(self.life.checked(current))
            self.state = before
            self.assertIsNone(self.life.interrupt(CONTINUE)[1])
            self.frozen()

    def test_owner_epoch_change_invalidates_published_ticket(self):
        old = self.ticket()
        self.life.prepare(old)
        self.state = replace(self.state, epoch=2)
        self.assertEqual(self.life.take(old), ())
        self.frozen()
        self.assertTrue(self.life.checked(self.inspect()))
        self.assertEqual(self.life.take(old), ())

    def test_sent_without_journal_row_still_fences(self):
        self.plan = self.plan.mark_sent(2)
        self.state = replace(self.state, plan=self.plan)
        self.life = self.create()
        advice, check = self.life.interrupt(CONTINUE)
        self.assertEqual(advice.decision, Decision.RECONCILE)
        self.assertEqual(advice.sent, (2,))
        self.assertIsNone(check)
        self.frozen()

    def test_stale_stop_is_terminal_before_snapshot_and_preserves_fences(self):
        for revision in (0, 2, True):
            request = replace(STOP, plan_revision=revision)
            self.retired.clear()
            self.life = self.create()
            self.assertTrue(self.life.remember("chart", HANDLE))
            ticket = self.ticket()
            self.life.prepare(ticket)
            before = self.state
            self.state = replace(before, outstanding=(Outstanding("mail.send", None, None),))
            advice, check = self.life.interrupt(request)
            self.assertEqual(advice.decision, Decision.STOP)
            self.assertEqual(advice.outstanding, self.state.outstanding)
            self.assertIsNone(check)
            self.assertEqual(self.retired, [True])
            self.state = before
            self.assertEqual(self.life.take(ticket), ())
            self.frozen()

    def test_stop_with_unavailable_snapshot_cannot_leave_live_state(self):
        def snapshot():
            if unavailable:
                self.assertEqual(self.retired, [True])
                raise RuntimeError("offline")
            return self.state

        unavailable = False
        self.life = TaskLifecycle(SCOPE, self.plan, snapshot=snapshot,
                                  retire_approvals=lambda: self.retired.append(True),
                                  revalidate=self.check)
        unavailable = True
        with self.assertRaises(RuntimeError):
            self.life.interrupt(STOP)
        self.frozen()

    def test_reentrant_stop_during_reference_validation(self):
        def check(*args):
            if armed:
                self.life.interrupt(replace(STOP, plan_revision=0))
            return self.check(*args)

        armed = False
        self.life = TaskLifecycle(SCOPE, self.plan, snapshot=lambda: self.state,
                                  retire_approvals=lambda: self.retired.append(True),
                                  revalidate=check)
        self.assertTrue(self.life.remember("chart", HANDLE))
        armed = True
        self.assertIsNone(self.life.resolve("chart"))
        self.frozen()
        self.assertEqual(self.retired, [True])

    def test_expiry_during_last_owner_read(self):
        reads = 0

        def snapshot():
            nonlocal reads
            if armed:
                reads += 1
                if reads == 3:  # entrance, post-revalidation, final owner read
                    self.now = 120
            return self.state

        armed = False
        life = TaskLifecycle(SCOPE, self.plan, snapshot=snapshot, retire_approvals=lambda: None,
                             revalidate=self.check, clock=lambda: self.now)
        self.assertTrue(life.remember("chart", HANDLE))
        armed = True
        self.assertIsNone(life.resolve("chart"))

    def test_new_outstanding_without_epoch_change_pauses_until_rechecked(self):
        before = self.state
        ticket = self.ticket()
        self.life.prepare(ticket)
        self.state = replace(before, outstanding=(Outstanding("handwriting", None, None),))
        self.assertIsNone(self.life.resolve("chart"))
        self.assertEqual(self.retired, [True])
        self.state = before
        self.frozen()
        self.assertTrue(self.life.checked(self.inspect()))
        self.assertEqual(self.life.take(ticket), ())
        self.assertEqual(self.life.resolve("chart"), HANDLE)

    def test_owner_hook_failures_close_permanently(self):
        for hook in ("snapshot", "retire"):
            def fail():
                raise RuntimeError("unavailable")

            def snapshot():
                return fail() if armed and hook == "snapshot" else self.state

            armed = False
            self.life = TaskLifecycle(SCOPE, self.plan, snapshot=snapshot,
                                      retire_approvals=fail if hook == "retire" else lambda: None,
                                      revalidate=self.check)
            self.assertTrue(self.life.remember("chart", HANDLE))
            armed = True
            with self.assertRaises(RuntimeError):
                self.life.interrupt(WAIT)
            armed = False
            self.frozen()
            self.assertEqual(self.life.interrupt(CONTINUE)[0].decision, Decision.STALE)

    def test_close_purges_handles_without_waiting_for_another_lookup(self):
        # A public resolve after close short-circuits before reaching the map.
        graph = self.life._refs
        self.assertIn("chart", graph._refs)
        self.life.close()
        self.assertFalse(graph._refs)

    def test_close_discards_published_hints_and_permanently_stops_preparation(self):
        prep = self.life._prep
        ticket = self.ticket()
        self.life.prepare(ticket)
        self.life.close()
        # Check the worker itself against the exact creating plan and epochs.
        self.assertEqual(prep.take(ticket, self.plan, scope=1, provider=1), ())
        prep.resume()
        self.assertIsNone(prep.begin(self.plan, 2, scope=1, provider=1))
