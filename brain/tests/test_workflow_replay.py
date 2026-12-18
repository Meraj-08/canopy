"""Exercise synchronous calls from competing threads and from inside callbacks."""
import sys
import unittest
from concurrent.futures import ThreadPoolExecutor
from copy import deepcopy
from pathlib import Path
from threading import Barrier, Event

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.workflows import WorkflowRunner, WorkflowSpec, WorkflowStep


def spec(*steps):
    return WorkflowSpec("fixture", "Example", "", (), steps)


PREP = WorkflowStep("prepare", "Prepare", "setup", rollback_action="restore")
EDIT = WorkflowStep("edit", "Edit", "modify", requires_confirm=True, max_retries=5)
END = WorkflowStep("end", "Finish", "finish", requires_confirm=True)


class TestReplay(unittest.TestCase):
    def test_simultaneous_approval_or_cancel_has_one_winner(self):
        for cancelling in [False, True]:
            barrier = Barrier(8)
            calls = []
            runner = WorkflowRunner(lambda step: (calls.append(step.step_id) is None, "ok"))
            ticket = runner.run(spec(EDIT), dry_run=False)

            def decide(i):
                barrier.wait(timeout=5)
                try:
                    if cancelling and i % 2:
                        runner.cancel(ticket)
                        return "cancel"
                    runner.approve_and_resume(ticket, "edit")
                    return "approve"
                except ValueError:
                    return "rejected"

            with ThreadPoolExecutor(8) as pool:
                results = list(pool.map(decide, range(8)))
            self.assertEqual(results.count("rejected"), 7)
            self.assertEqual(calls, ["edit"] if "approve" in results else [])
            with self.assertRaises(ValueError):
                runner.approve_and_resume(ticket, "edit")

    def test_while_approved_action_runs_other_mutations_fail_fast(self):
        started, finish = Event(), Event()
        def execute(step):
            started.set()
            return finish.wait(5), "ok"
        runner = WorkflowRunner(execute)
        ticket = runner.run(spec(EDIT, END), False)
        with ThreadPoolExecutor(1) as pool:
            result = pool.submit(runner.approve_and_resume, ticket, "edit")
            try:
                self.assertTrue(started.wait(2))
                with self.assertRaises(ValueError):
                    runner.cancel(ticket)
                with self.assertRaises(ValueError):
                    runner.approve_and_resume(ticket, "edit")
                with self.assertRaises(RuntimeError):
                    runner.run(spec(END), False)
                self.assertTrue(runner.run(spec(PREP)).succeeded)
            finally:
                finish.set()
            next_ticket = result.result(timeout=2)
        self.assertEqual(next_ticket.records[-1].step_id, "end")
        runner.cancel(next_ticket)

    def test_callback_reentry_cannot_steal_the_next_gate(self):
        results = []
        def attempt(step):
            for call in (lambda: runner.run(spec(END), False), lambda: runner.cancel(ticket),
                         lambda: runner.approve_and_resume(ticket, "edit")):
                try:
                    call()
                except (ValueError, RuntimeError) as exc:
                    results.append(type(exc))
            return True, "ok"
        runner = WorkflowRunner(attempt)
        ticket = runner.run(spec(EDIT, END), False)
        after = runner.approve_and_resume(ticket, "edit")
        self.assertEqual(results, [RuntimeError, ValueError, ValueError])
        self.assertEqual(after.records[-1].status, "awaiting_confirm")
        runner.cancel(after)

    def test_exception_and_rollback_errors_are_reported_without_replay(self):
        calls, restores = [], []
        def execute(step):
            calls.append(step.step_id)
            if step.step_id == "edit":
                raise OSError("sensitive draft")
            return True, "ok"
        def rollback(step):
            restores.append(step.step_id)
            if step.step_id == "three":
                raise RuntimeError("sensitive draft")
            return step.step_id != "two"
        runner = WorkflowRunner(execute, rollback=rollback)
        ticket = runner.run(spec(PREP, WorkflowStep("two", "", "", rollback_action="undo"),
                                 WorkflowStep("three", "", "", rollback_action="undo"), EDIT, END), False)
        report = runner.approve_and_resume(ticket, "edit")
        self.assertFalse(report.succeeded)
        self.assertNotIn("sensitive draft", str(report))
        self.assertEqual((report.records[-1].status, report.records[-1].attempts), ("failed", 1))
        self.assertEqual(calls, ["prepare", "two", "three", "edit"])
        self.assertEqual(restores, ["three", "two", "prepare"])
        self.assertEqual(report.rollback_failed_steps, ["three", "two"])
        self.assertEqual(report.rolled_back_steps, ["prepare"])
        with self.assertRaises(ValueError):
            runner.approve_and_resume(ticket, "edit")
        self.assertTrue(runner.run(spec(PREP), False).succeeded)

    def test_history_and_nested_params_are_private_across_multiple_pauses(self):
        shared = {"items": ["original"]}
        observed = []
        def execute(step):
            observed.append(step.params["items"][0])
            step.params["items"].clear()
            return True, "ok"
        runner = WorkflowRunner(execute)
        request = spec(*(WorkflowStep(key, key, key, shared, requires_confirm=i > 0)
                         for i, key in enumerate(("prepare", "edit", "end"))))
        first = runner.run(request, False)
        with self.assertRaises(ValueError):
            runner.approve_and_resume(deepcopy(first), "edit")
        first.records[0].step_id = "forged"
        shared["items"].clear()
        second = runner.approve_and_resume(first, "edit")
        second.records.clear()
        second.workflow_id = "forged"
        report = runner.approve_and_resume(second, "end")
        self.assertEqual(report.workflow_id, "fixture")
        self.assertEqual([r.step_id for r in report.records], ["prepare", "edit", "end"])
        self.assertEqual(observed, ["original"] * 3)

    def test_malformed_reply_never_retries_uncertain_effect(self):
        report = WorkflowRunner(lambda _: ("yes", "ok")).run(
            spec(WorkflowStep("a", "A", "a", max_retries=4)), False)
        self.assertFalse(report.succeeded)
        self.assertEqual(report.records[0].attempts, 1)
