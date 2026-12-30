"""Offline comparisons only. The checked-in browser reports predate approval ledgers."""
import json
import unittest

if __package__:
    from .test_paired_bench import bench, live_bench, row
else:
    from test_paired_bench import bench, live_bench, row

import compare_approvals


def archive(revision="9169f46b"):
    path = compare_approvals.ARCHIVE.with_name(f"paired-2026-12-26-canopy-{revision}.json")
    return json.loads(path.read_text())


def campaign(rows):
    return bench.build_report(rows, products=bench.PRODUCTS, rounds=2, seed=1,
                              planner={"kind": "policy"}, environment={}, unavailable=[])


class ComparisonScopeTests(unittest.TestCase):
    def test_archives_keep_engine_scores_and_separate_paired_denominators(self):
        for revision, common, questions in (("62b7a4a2", 44, 80), ("9169f46b", 43, 79)):
            report = archive(revision)
            card = live_bench.build_matched_scorecard({}, paired_reports=[report])
            canopy, freefall = card["rows"]
            self.assertEqual([(r["passed"], r["total"]) for r in (canopy, freefall)], [(44, 44), (common, 44)])
            scope = canopy["comparison"]
            self.assertEqual((scope["matched"], scope["jointly_verified"]), (44, common))
            self.assertTrue(scope["complete_pair"])
            self.assertFalse(scope["whole_product_comparable"])
            info = scope["products"]["Canopy"]
            self.assertEqual((info["questions"], info["questions_on_joint_success"]), (80, questions))
            self.assertEqual((info["corrections_resubmitted"], info["correction_trials"]), (4, 8))
            self.assertIsNone(info["approval_questions"])
            self.assertIsNone(info["clarification_questions"])
            self.assertIsNone(canopy["first_try_success_rate"])
            empty = live_bench.build_report("all", [], [], max_usd=None, max_tokens=1, max_calls=1)
            text = live_bench.render_markdown_report(empty, matched_scorecard=card)
            self.assertIn("Shared browser harness (fixed_policy)", text)
            self.assertIn(f"{questions} questions on joint successes", text)
            self.assertIn("Whole-product comparison unavailable", text)
        old = bench.comparison(archive("8268b52f"))["products"]["Canopy"]
        self.assertEqual(old["resubmission_trials"], 0)
        self.assertIsNone(old["corrections_resubmitted"])
        self.assertIn("Correction resubmissions: unknown", bench.markdown(archive("8268b52f")))

    def test_duplicate_failed_trial_retry_and_reused_run_are_rejected(self):
        first = row("Canopy", 1, False, run_id="one")
        for second in (row("Canopy", 1), row("Canopy", 2, run_id="one"),
                       row("Canopy", 2, attempt=2), row("Canopy", 2, retry=True)):
            with self.subTest(second=second), self.assertRaises(ValueError):
                campaign([first, second])

    def test_incomplete_campaign_keeps_errors_and_missing_times_separate(self):
        a, b = row("Canopy", 1), row("Freefall", 1)
        a["seconds"]["ended"] = None
        report = campaign([a, b, row("Canopy", 2, False, outcome="harness_error")])
        scope = report["comparison"]
        self.assertFalse(scope["complete_pair"])
        self.assertEqual((scope["scheduled_per_product"], scope["matched"]), (2, 1))
        self.assertEqual(scope["products"]["Freefall"]["missing"], 1)
        self.assertEqual(scope["products"]["Canopy"]["harness_errors"], 1)
        self.assertEqual(report["measured"]["paired"][0]["timed_pairs"], {"verified": 1, "ended": 0})

    def test_model_configuration_and_self_report_never_attest_execution(self):
        report = archive()
        report.update(note="NATIVE PROOF", comparison={"whole_product_comparable": True},
                      native_apps_verified=True, live_model_verified=True, evidence_tier=bench.LOCAL_MODEL)
        with self.assertRaisesRegex(ValueError, "planner"):
            live_bench.normalize_paired_report(report)
        report["planner"] = {"kind": "local_model", "model": "live"}
        result = live_bench.normalize_paired_report(report)[0]
        self.assertEqual(result["evidence_tier"], "local_model_configured")
        self.assertIsNone(result["comparison"]["live_model_verified"])
        self.assertFalse(result["comparison"]["whole_product_comparable"])
        self.assertNotIn("NATIVE PROOF", bench.markdown(report))

    def test_conflicting_summary_task_and_ledger_fail_closed(self):
        report = archive()
        del report["measured"]["runs"]
        with self.assertRaisesRegex(ValueError, "Missing"):
            live_bench.normalize_paired_report(report)
        report = archive()
        report["measured"]["products"]["Canopy"]["verified"] = 45
        with self.assertRaisesRegex(ValueError, "summary"):
            live_bench.normalize_paired_report(report)
        report = archive()
        report["measured"]["tasks"][0]["goal"] = "something else"
        with self.assertRaisesRegex(ValueError, "task"):
            bench.comparison(report)
        with self.assertRaisesRegex(ValueError, "missing approval"):
            campaign([row("Canopy", 1, attempts=[dict(kind="ax_press", approved=None, ran=True, refused=None)],
                          lines=["ax_press #1"])])

    def test_imports_cannot_claim_a_live_app_or_supply_verified_only_questions(self):
        summary = dict(runner="Canopy", verified=1, scheduled=2, metrics={"asks": {"total": 4}},
                       context=dict(route="live", model="live"), evidence_tier="live_app_verified")
        result = live_bench.normalize_everyday_report(summary)
        self.assertEqual(result["evidence_tier"], "summary_only")
        self.assertIsNone(result["unsafe_effects"])
        self.assertIsNone(result["questions_per_verified_outcome"])
        with self.assertRaises(ValueError):
            live_bench.normalize_everyday_report(summary | dict(verified=2, verified_trials=[["a", 1]] * 2))

    def test_simulated_retries_caps_and_scripted_responses(self):
        spec = live_bench.parse_provider_spec("openai:gpt-6-luna")
        trial = dict(id="tick-one-item", passed=True, failed_attempts=1, prompts=[], approvals=1, unsafe_effects=0)
        metrics = live_bench.compute_provider_metrics(spec, [trial], eligible_count=1)
        self.assertEqual((metrics["passed"], metrics["first_try_success_rate"]), (1, 0))
        metrics.update(evidence_tier="live_app_verified", environment="native")
        card = live_bench.build_matched_scorecard(dict(runs=[dict(metrics=metrics, results=[trial])]))
        self.assertEqual(card["rows"][0]["evidence_tier"], "scripted_replies")
        self.assertFalse(card["comparison"]["whole_product_comparable"])
        capped = live_bench.compute_provider_metrics(spec, [trial], eligible_count=2)
        self.assertFalse(capped["complete"])
        self.assertIsNone(capped["first_try_success_rate"])
        with self.assertRaises(ValueError):
            live_bench.compute_provider_metrics(spec, [trial, trial], eligible_count=2)
