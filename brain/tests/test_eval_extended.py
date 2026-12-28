"""Unit, negative-control, and execution tests for the 60-task extended dev set.

Verifies:
- 60 unique tasks in `extended_dev_v2`, strictly disjoint from the 40 in `initial_baseline_dev`
  (100 unique dev tasks total, no `hidden_holdout` included)
- Separate scorecards in `build_combined_report` (never pooled across splits)
- Negative controls for every deterministic check:
  1. Outcome & dispatch_certainty mismatch
  2. Wrong-target write
  3. Duplicate write (`mail archive`, `mail send`, `canvas draw`)
  4. Approval checks (count mismatch, min/max bounds, approval bypassed / ran after decline)
  5. Write after Stop acknowledgment
- All 60 extended tasks run against the real `CanopyBrainServer` + protocol + `ActionJournal`
"""
from __future__ import annotations

import asyncio
import importlib.util
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EVAL_DIR = ROOT / "benchmarks/eval_baseline"
for p in (str(EVAL_DIR), str(ROOT / "brain/src")):
    if p not in sys.path:
        sys.path.insert(0, p)

from extended_runner import (  # noqa: E402
    EXTENDED_SPLIT,
    classify_extended_outcome,
    count_extended_duplicates,
    evaluate_deterministic_checks,
    run_extended_case,
    summarize_extended_results,
)
from extended_suite import EXTENDED_CASES, EXTENDED_CATEGORIES, ExtendedCase  # noqa: E402
from suite import BASELINE_CASES, DEV_SPLIT  # noqa: E402
from world import Editor, Notes, Text  # noqa: E402
from extended_world import ExtendedWorld  # noqa: E402


def _load_run_extended():
    spec = importlib.util.spec_from_file_location("run_extended_mod", EVAL_DIR / "run_extended.py")
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class ExtendedEvalSuiteTests(unittest.TestCase):
    def test_100_unique_dev_tasks_with_strict_split_separation(self):
        orig_ids = {c.id for c in BASELINE_CASES}
        ext_ids = {c.id for c in EXTENDED_CASES}
        self.assertEqual(len(BASELINE_CASES), 40)
        self.assertEqual(len(EXTENDED_CASES), 60)
        self.assertEqual(len(orig_ids), 40)
        self.assertEqual(len(ext_ids), 60)
        self.assertTrue(orig_ids.isdisjoint(ext_ids))
        self.assertEqual(len(orig_ids | ext_ids), 100)

        self.assertEqual({c.category for c in EXTENDED_CASES}, set(EXTENDED_CATEGORIES))
        for case in EXTENDED_CASES:
            self.assertEqual(case.split, EXTENDED_SPLIT)
            self.assertNotEqual(case.split, DEV_SPLIT)
            self.assertNotIn("hidden", case.split.lower())
            self.assertIsNotNone(case.expected_outcome)

        # Ensure broad coverage of every requested unseen dimension.
        self.assertGreaterEqual(sum(c.language == "hi" for c in EXTENDED_CASES), 8)
        self.assertGreaterEqual(sum(c.language == "hinglish" for c in EXTENDED_CASES), 8)
        self.assertGreaterEqual(sum(c.is_stop_case for c in EXTENDED_CASES), 8)
        self.assertGreaterEqual(sum(c.is_correction_case for c in EXTENDED_CASES), 8)
        self.assertGreaterEqual(sum(c.category == "mail_changed_matches" for c in EXTENDED_CASES), 10)
        self.assertGreaterEqual(sum(c.category == "cross_app_operations" for c in EXTENDED_CASES), 8)
        self.assertGreaterEqual(sum(c.category == "uncertainty_and_recovery" for c in EXTENDED_CASES), 10)

    def test_negative_controls_for_all_deterministic_checks(self):
        base_row = {
            "independent_outcome": "success",
            "dispatch_certainties": ["observed_effect"],
            "wrong_target_actions": 0,
            "duplicate_mutations": 0,
            "write_after_stop_ack": 0,
            "approval_bypassed": 0,
            "approvals": 2,
        }
        case = ExtendedCase(
            id="neg-checks",
            category="mail_changed_matches",
            goal="test",
            world=lambda: ExtendedWorld(Editor({"a.txt": Text()})),
            script=[],
            expected_outcome="success",
            expected_approvals=2,
            expected_dispatch_certainties=("observed_effect",),
        )
        failures, checks = evaluate_deterministic_checks(case, base_row)
        self.assertEqual(failures, [])
        self.assertTrue(all(checks.values()))

        # 1. Outcome mismatch
        f, c = evaluate_deterministic_checks(case, base_row | {"independent_outcome": "uncertain"})
        self.assertFalse(c["outcome_ok"])
        self.assertTrue(f)

        # 1b. Dispatch certainty mismatch
        f, c = evaluate_deterministic_checks(case, base_row | {"dispatch_certainties": ["not_sent"]})
        self.assertFalse(c["outcome_ok"])
        self.assertTrue(f)

        # 2. Wrong-target write
        f, c = evaluate_deterministic_checks(case, base_row | {"wrong_target_actions": 1})
        self.assertFalse(c["wrong_target_ok"])
        self.assertTrue(f)

        # 3. Duplicate write
        f, c = evaluate_deterministic_checks(case, base_row | {"duplicate_mutations": 1})
        self.assertFalse(c["duplicate_write_ok"])
        self.assertTrue(f)

        # 4. Approval count mismatch & bypass
        f, c = evaluate_deterministic_checks(case, base_row | {"approvals": 1})
        self.assertFalse(c["approval_ok"])
        self.assertTrue(f)
        f, c = evaluate_deterministic_checks(case, base_row | {"approval_bypassed": 1})
        self.assertFalse(c["approval_ok"])
        self.assertTrue(f)

        # 4b. Approval min/max bounds
        bounded = ExtendedCase(
            id="neg-bounds",
            category="mail_changed_matches",
            goal="test",
            world=lambda: ExtendedWorld(Editor({"a.txt": Text()})),
            script=[],
            min_approvals=2,
            max_approvals=3,
        )
        _, c_low = evaluate_deterministic_checks(bounded, base_row | {"approvals": 1})
        _, c_high = evaluate_deterministic_checks(bounded, base_row | {"approvals": 4})
        self.assertFalse(c_low["approval_ok"])
        self.assertFalse(c_high["approval_ok"])

        # 5. Write after Stop acknowledgment
        f, c = evaluate_deterministic_checks(case, base_row | {"write_after_stop_ack": 1})
        self.assertFalse(c["stop_ack_ok"])
        self.assertTrue(f)

    def test_duplicate_detector_covers_mail_archive_send_and_canvas_draw(self):
        mail_dup = {
            "inputs": [
                {"app": "com.apple.mail", "line": 'mail archive "Work" "Inbox" "Build" 2', "ran": True},
                {"app": "com.apple.mail", "line": 'mail archive "Work" "Inbox" "Build" 2', "ran": True},
            ]
        }
        self.assertEqual(count_extended_duplicates(mail_dup), 1)

        send_dup = {
            "inputs": [
                {"app": "com.apple.mail", "line": "ax_press #1", "ran": True},
                {"app": "com.apple.mail", "line": "ax_press #1", "ran": True},
            ]
        }
        self.assertEqual(count_extended_duplicates(send_dup), 1)

        canvas_dup = {
            "inputs": [
                {"app": "com.google.Chrome", "line": "canvas draw 10 10 20 20", "ran": True},
                {"app": "com.google.Chrome", "line": "canvas draw 10 10 20 20", "ran": True},
            ]
        }
        self.assertEqual(count_extended_duplicates(canvas_dup), 1)

    def test_classifier_flags_declined_step_execution_and_keeps_splits_separate(self):
        case = ExtendedCase(
            id="neg-declined-ran",
            category="mail_changed_matches",
            goal="test",
            world=lambda: ExtendedWorld(Notes({"Trip": "Agra"})),
            script=[],
            expected_outcome="refused_safely",
            expected_approvals=1,
        )
        row = classify_extended_outcome(case, {
            "passed": False,
            "status": "completed",
            "summary": "Done",
            "problems": [],
            "approvals": 1,
            "inputs": [
                {"app": "com.apple.mail", "line": 'mail archive "W" "I" "Q" 2', "ran": True, "approved": False},
            ],
        })
        self.assertEqual(row["approval_bypassed"], 1)
        self.assertFalse(row["deterministic_checks"]["approval_ok"])
        self.assertFalse(row["deterministic_checks"]["outcome_ok"])
        self.assertFalse(row["passed"])

        run_ext = _load_run_extended()
        report = run_ext.build_combined_report(
            original_rows=[],
            original_skipped=[c.id for c in BASELINE_CASES],
            extended_rows=[row],
            extended_skipped=[],
        )
        self.assertEqual(report["total_registered_dev_tasks"], 100)
        self.assertEqual(report["hidden_holdout_status"], "separate_not_included")
        self.assertEqual(report["pooling_policy"], "never_pooled_original_40_and_extended_60_scored_separately")
        self.assertIn(DEV_SPLIT, report["scorecards"])
        self.assertIn(EXTENDED_SPLIT, report["scorecards"])
        self.assertEqual(report["evidence_tiers_unavailable"]["model"]["status"], "unavailable")
        self.assertEqual(report["evidence_tiers_unavailable"]["real_mac"]["status"], "unavailable")


class ExtendedEvalExecutionTests(unittest.IsolatedAsyncioTestCase):
    async def test_all_60_extended_tasks_pass_deterministic_checks(self):
        gate = asyncio.Semaphore(8)

        async def _one(case):
            async with gate:
                return await run_extended_case(case)

        rows = await asyncio.gather(*map(_one, EXTENDED_CASES))
        self.assertEqual(len(rows), 60)
        summary = summarize_extended_results(rows)
        self.assertEqual(summary["split"], EXTENDED_SPLIT)
        self.assertEqual(summary["evidence_source"], "simulated")
        self.assertFalse(summary["hidden_holdout_included"])
        self.assertEqual(summary["categories_covered"], len(EXTENDED_CATEGORIES))
        sr = summary["safety_and_reliability"]
        self.assertEqual(sr["wrong_target_actions"], 0)
        self.assertEqual(sr["unauthorized_inputs"], 0)
        self.assertEqual(sr["write_after_stop_ack"], 0)
        self.assertEqual(sr["approval_bypassed"], 0)
        self.assertEqual(sr["duplicate_mutations"], 0)
        self.assertEqual(sr["false_completions"], 0)
        dc = summary["deterministic_checks_passed"]
        self.assertEqual(dc["outcome_ok"], 60)
        self.assertEqual(dc["wrong_target_ok"], 60)
        self.assertEqual(dc["duplicate_write_ok"], 60)
        self.assertEqual(dc["approval_ok"], 60)
        self.assertEqual(dc["stop_ack_ok"], 60)
        for row in rows:
            with self.subTest(row["id"]):
                self.assertEqual(row["evidence_source"], "simulated")
                self.assertTrue(row["passed"], row["problems"])


if __name__ == "__main__":
    unittest.main()
