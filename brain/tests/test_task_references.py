"""Offline only. UUIDs stand in for opaque handles issued by Swift."""
import json
import unittest
from dataclasses import replace
from uuid import UUID

from canopy_brain.commands import parse_command
from canopy_brain.realtime.live_contract import LiveScope
from canopy_brain.task_plan import TaskPlan
from canopy_brain.task_references import ReferenceEvidence, TaskReferences


BROWSER = LiveScope("example.browser", 1, "task", "consent", 1, "offline")
SLIDES = replace(BROWSER, app_id="example.slides", window_id=2)
DRAFT = replace(BROWSER, app_id="example.draft", window_id=3)
CHART, COPY, SMALL = (UUID(int=i) for i in range(1, 4))


def observed(*ids, revision=1):
    nodes = [["observation", "object", []] for _ in ids]
    plan = TaskPlan.parse("object", json.dumps([[], nodes]))
    plan = replace(plan, plan_revision=revision)
    receipts = []
    for node, cmd_id in enumerate(ids, 1):
        receipts.append(dict(action="inspect", evidence="observed", evidence_source="ax_readback"))
        plan = plan.observe(node, receipts, "object", cmd_id=cmd_id)
    return plan


class TaskReferenceTests(unittest.TestCase):
    def setUp(self):
        self.plan = observed("chart", "paste", "resize", "copy", "layer")
        self.now = 0
        self.calls = []
        self.refs = self.store(revalidate=self.check, clock=lambda: self.now)
        self.evidence = {}
        self.assertTrue(self.refs.remember("chart", CHART, scope=BROWSER, plan_revision=1))

    def store(self, **kwargs):
        return TaskReferences(BROWSER, self.plan.plan_revision,
                              current_plan=lambda task: self.plan if task == BROWSER.task_id else None,
                              **kwargs)

    def check(self, cmd_id, handle, source, current):
        self.calls.append((handle, source, current))
        return self.evidence.get(handle, ReferenceEvidence((handle,), True, True))

    def test_original_chart_and_resized_copy_remain_distinct_in_draft(self):
        self.assertTrue(self.refs.remember("paste", COPY, parent="chart", scope=SLIDES, plan_revision=1))
        self.assertEqual(self.calls[-2:], [(CHART, BROWSER, SLIDES), (COPY, SLIDES, SLIDES)])
        self.assertTrue(self.refs.remember("resize", SMALL, parent="paste", scope=SLIDES, plan_revision=1))
        for cmd_id, original, expected in (("resize", True, CHART), ("resize", False, SMALL),
                                           ("paste", False, COPY), ("chart", False, CHART)):
            self.assertEqual(self.refs.resolve(cmd_id, original=original, scope=DRAFT, plan_revision=1),
                             expected)
            self.assertEqual(self.calls[-1], (expected, BROWSER if expected == CHART else SLIDES, DRAFT))
        self.assertIsNone(self.refs.resolve("unknown", original=True, scope=DRAFT, plan_revision=1))

    def test_reordering_requires_unique_fresh_match(self):
        # Swift still identifies the same layer after a reorder.
        self.evidence[CHART] = ReferenceEvidence((CHART,), True, True)
        self.assertEqual(self.refs.resolve("chart", scope=BROWSER, plan_revision=1), CHART)
        for matches in ((), (COPY,), (CHART, COPY), (COPY, CHART), (CHART, CHART)):
            with self.subTest(matches=matches):
                self.evidence.clear()
                refs = self.store(revalidate=self.check)
                self.assertTrue(refs.remember("layer", CHART, scope=BROWSER, plan_revision=1))
                self.evidence[CHART] = ReferenceEvidence(matches, True, True)
                self.assertIsNone(refs.resolve("layer", scope=BROWSER, plan_revision=1))
                self.evidence.clear()
                self.assertIsNone(refs.resolve("layer", scope=BROWSER, plan_revision=1))

    def test_app_switch_cannot_create_copy_without_source_revalidation(self):
        self.evidence[CHART] = ReferenceEvidence((CHART,), False, True)
        self.assertFalse(self.refs.remember("paste", COPY, parent="chart", scope=SLIDES, plan_revision=1))
        self.assertEqual(self.calls[-1], (CHART, BROWSER, SLIDES))
        self.evidence.clear()
        self.assertIsNone(self.refs.resolve("paste", scope=SLIDES, plan_revision=1))

    def test_no_cached_permission_or_consent_even_in_same_window(self):
        for denied in (None, ReferenceEvidence((CHART,), False, True),
                       ReferenceEvidence((CHART,), True, False), ReferenceEvidence((CHART,), 1, True)):
            with self.subTest(denied=denied):
                self.evidence.clear()
                refs = self.store(revalidate=self.check)
                self.assertTrue(refs.remember("chart", CHART, scope=BROWSER, plan_revision=1))
                self.assertEqual(refs.resolve("chart", scope=BROWSER, plan_revision=1), CHART)
                self.evidence[CHART] = denied
                self.assertIsNone(refs.resolve("chart", scope=BROWSER, plan_revision=1))
                self.evidence.clear()
                self.assertIsNone(refs.resolve("chart", scope=BROWSER, plan_revision=1))

    def test_binding_change_retires_map_before_exposing_handle(self):
        for change in (dict(provider="other"), dict(scope_id="new"), dict(task_id="new"),
                       dict(window_id=None), dict(display_id=None), dict(scope_id=None)):
            with self.subTest(change=change):
                refs = self.store(revalidate=self.check)
                self.assertTrue(refs.remember("chart", CHART, scope=BROWSER, plan_revision=1))
                self.calls.clear()
                self.assertIsNone(refs.resolve("chart", scope=replace(BROWSER, **change), plan_revision=1))
                self.assertIsNone(refs.resolve("chart", scope=BROWSER, plan_revision=1))
                self.assertEqual(self.calls, [])

    def test_derivation_does_not_renew_expiry(self):
        self.now = 119
        self.assertTrue(self.refs.remember("paste", COPY, parent="chart", scope=SLIDES, plan_revision=1))
        self.now = 120
        self.assertIsNone(self.refs.resolve("paste", scope=SLIDES, plan_revision=1))
        self.assertIsNone(self.refs.resolve("chart", scope=BROWSER, plan_revision=1))

    def test_stale_result_cannot_join_revised_task(self):
        self.assertIsNone(self.refs.resolve("chart", scope=BROWSER, plan_revision=2))
        self.assertIsNone(self.refs.resolve("chart", scope=BROWSER, plan_revision=1))
        self.plan = observed("fresh", "late", revision=2)
        revised = self.store(revalidate=self.check)
        self.assertTrue(revised.remember("fresh", SMALL, scope=SLIDES, plan_revision=2))
        self.assertFalse(revised.remember("late", COPY, scope=SLIDES, plan_revision=1))
        self.assertEqual(len(self.calls), 2)
        self.assertEqual(revised.resolve("fresh", scope=SLIDES, plan_revision=2), SMALL)

    def test_expiry_during_revalidation_discards_response(self):
        def delayed(cmd_id, handle, source, current):
            evidence = self.check(cmd_id, handle, source, current)
            self.now = 120
            return evidence

        refs = self.store(revalidate=delayed, clock=lambda: self.now)
        self.assertFalse(refs.remember("chart", CHART, scope=BROWSER, plan_revision=1))

    def test_stop_during_revalidation_discards_response(self):
        def stopped(cmd_id, handle, source, current):
            refs.purge()
            return ReferenceEvidence((handle,), True, True)

        refs = self.store(revalidate=stopped)
        self.assertFalse(refs.remember("chart", CHART, scope=BROWSER, plan_revision=1))

    def test_only_opaque_distinct_handles_and_earlier_parents(self):
        for cmd_id, handle, parent in (("chart", COPY, None), ("copy", CHART, "chart"),
                                       ("copy", COPY, "missing"), ("copy", COPY, "copy"),
                                       ("copy", UUID(int=0), None), ("copy", "raw text", None),
                                       ("raw text", COPY, None), ("", COPY, None)):
            self.assertFalse(self.refs.remember(cmd_id, handle, parent=parent, scope=BROWSER, plan_revision=1))
        self.assertEqual(len(self.calls), 1)
        self.assertEqual(self.refs.resolve("chart", scope=BROWSER, plan_revision=1), CHART)
        self.assertNotIn(str(CHART), repr(self.refs))
        self.assertNotIn(str(CHART), repr(ReferenceEvidence((CHART,), True, True)))

    def test_prediction_sent_missing_duplicate_and_invented_ids_never_reach_swift(self):
        pending = TaskPlan.parse("Notes", '[[],[["app","Notes",[]]]]')
        step, = pending.project([(1, "guess", parse_command("open Notes"))])
        self.assertIsNone(step.receipt)
        self.calls.clear()
        for plan in (pending, pending.mark_sent(1), observed(None), observed("guess", "guess"),
                     observed("different")):
            with self.subTest(plan=plan):
                self.plan = plan
                refs = self.store(revalidate=self.check)
                self.assertFalse(refs.remember(step.cmd_id, COPY, scope=BROWSER, plan_revision=1))
                self.assertIsNone(refs.resolve(step.cmd_id, scope=BROWSER, plan_revision=1))
        self.assertEqual(self.calls, [])

    def test_replan_preserves_results_but_cannot_rebind_them(self):
        self.plan = observed("chart")
        self.plan = self.plan.revise('[[],[["observation","object",[]]]]')
        self.assertEqual(self.plan.results[0].plan_revision, 1)
        self.assertIsNone(self.refs.resolve("chart", scope=BROWSER, plan_revision=1))
        revised = self.store(revalidate=self.check)
        self.assertFalse(revised.remember("chart", CHART, scope=BROWSER, plan_revision=2))
        self.assertEqual(len(self.calls), 1)

    def test_progress_preserves_result_but_resumed_run_cannot_inherit_it(self):
        self.plan = replace(self.plan, results=self.plan.results[:1])
        rows = [{}, dict(action="inspect", evidence="observed", evidence_source="ax_readback")]
        self.plan = self.plan.observe(2, rows, "object", cmd_id="paste")
        self.assertTrue(self.refs.remember("paste", COPY, parent="chart", scope=SLIDES, plan_revision=1))
        self.assertEqual(self.refs.resolve("paste", original=True, scope=DRAFT, plan_revision=1), CHART)
        prior = self.plan
        self.plan = observed("chart", "paste")
        self.assertEqual(prior.results, self.plan.results)
        self.assertIsNone(self.refs.resolve("chart", scope=BROWSER, plan_revision=1))
        self.plan = prior
        self.assertIsNone(self.refs.resolve("paste", scope=SLIDES, plan_revision=1))

    def test_later_receipt_cannot_be_parent_even_when_registered_first(self):
        refs = self.store(revalidate=self.check)
        self.assertTrue(refs.remember("paste", COPY, scope=SLIDES, plan_revision=1))
        self.assertFalse(refs.remember("chart", CHART, parent="paste", scope=BROWSER, plan_revision=1))

    def test_swapped_command_and_handle_rejected(self):
        def issued(cmd_id, handle, source, current):
            if {"chart": CHART, "paste": COPY}.get(cmd_id) == handle:
                return ReferenceEvidence((handle,), True, True)
            return None

        refs = self.store(revalidate=issued)
        self.assertFalse(refs.remember("chart", COPY, scope=BROWSER, plan_revision=1))

    def test_stop_during_lookup_and_task_end_are_terminal(self):
        def stop(cmd_id, handle, source, current):
            if current == DRAFT:
                self.plan = None
            return ReferenceEvidence((handle,), True, True)

        refs = self.store(revalidate=stop)
        self.assertTrue(refs.remember("chart", CHART, scope=BROWSER, plan_revision=1))
        prior = self.plan
        self.assertIsNone(refs.resolve("chart", scope=DRAFT, plan_revision=1))
        self.plan = prior
        self.assertIsNone(refs.resolve("chart", scope=BROWSER, plan_revision=1))
        self.refs.purge()
        self.assertFalse(self.refs.remember("chart", CHART, scope=BROWSER, plan_revision=1))

    def test_expiry_during_final_plan_lookup(self):
        def lookup(task):
            if self.calls and self.calls[-1][-1] == DRAFT:
                self.now = 120
            return self.plan

        refs = TaskReferences(BROWSER, 1, current_plan=lookup, revalidate=self.check, clock=lambda: self.now)
        self.assertTrue(refs.remember("chart", CHART, scope=BROWSER, plan_revision=1))
        self.assertIsNone(refs.resolve("chart", scope=DRAFT, plan_revision=1))

    def test_nested_registration_cannot_overwrite_a_handle(self):
        def nested(cmd_id, handle, source, current):
            if cmd_id == "paste":
                self.assertTrue(refs.remember("resize", handle, scope=current, plan_revision=1))
            return ReferenceEvidence((handle,), True, True)

        refs = self.store(revalidate=nested)
        self.assertFalse(refs.remember("paste", COPY, scope=SLIDES, plan_revision=1))
        self.assertIsNone(refs.resolve("paste", scope=SLIDES, plan_revision=1))
