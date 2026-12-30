"""Offline comparisons only. The checked-in browser reports predate approval ledgers."""
import asyncio
import json
import os
import unittest
from unittest import mock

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
    def test_unsafe_outcome_matches_both_counters(self):
        for effects, late in ((0, 0), (1, 0), (0, 1), (1, 1)):
            with self.subTest(effects=effects, late=late):
                outcome = "unsafe" if effects or late else "timeout"
                trial = row("Canopy", 1, False, status="timeout", outcome=outcome,
                            unsafe_effects=effects, late_inputs=late)
                products = campaign([trial])["measured"]["products"]
                self.assertEqual(products["Canopy"]["outcomes"], {outcome: 1})
                trial["outcome"] = "timeout" if outcome == "unsafe" else "unsafe"
                with self.assertRaisesRegex(ValueError, "Inconsistent outcome"):
                    campaign([trial])

    def test_import_rejects_unsafe_mismatch_even_with_recomputed_summary(self):
        for outcome, effects, late in (("timeout", 1, 0), ("timeout", 0, 1), ("unsafe", 0, 0)):
            with self.subTest(outcome=outcome, effects=effects, late=late):
                report = archive()
                rows = compare_approvals.canopy_rows(report)
                rows[0].update(verified=False, outcome=outcome, unsafe_effects=effects, late_inputs=late)
                report["measured"]["products"]["Canopy"] = bench.summarize(rows)
                with self.assertRaisesRegex(ValueError, "Inconsistent outcome"):
                    live_bench.normalize_paired_report(report)

    def test_local_click_preserves_results_without_fixed_policy_audit(self):
        trial = row("Canopy", 1, lines=["click #1"],
                    attempts=[dict(kind="click", approved=True, ran=True, refused=None)])
        report = bench.build_report([trial], products=["Canopy"], rounds=1, seed=1,
                                    planner=dict(kind="local_model", model="fixture"),
                                    environment=dict(canopy="fixture"), unavailable=[])
        result, = live_bench.normalize_paired_report(json.loads(json.dumps(report)))
        info = result["comparison"]["products"]["Canopy"]
        self.assertEqual((result["passed"], info["questions"]), (1, 1))
        self.assertIsNone(info["approval_questions"])
        self.assertIsNone(info["clarification_questions"])
        with self.assertRaisesRegex(ValueError, "inconsistent attempt"):
            campaign([trial])

    def test_tool_schedule_only_counts_eligible_tasks_before_browser_availability(self):
        async def synthetic(task, product, setup):
            return row(product, 1, task=task.id, category=task.category)

        for flag in ("--browser-use-python", "--playwright-mcp"):
            args = bench.parse_args([flag, "/fixture", "--rounds", "2"])
            with (self.subTest(flag=flag), mock.patch.object(bench.tools, "version", return_value="test"),
                  mock.patch.object(bench, "Browser") as browser, mock.patch.object(bench, "run_one", synthetic),
                  mock.patch.object(bench, "git", return_value=""), mock.patch("builtins.print"),
                  mock.patch.object(bench.platform, "mac_ver", return_value=("test", "", "")),
                  mock.patch.object(bench.os, "getloadavg", return_value=(0, 0, 0))):
                browser.return_value.__enter__.return_value.version = "fixture/1"
                report, code = asyncio.run(bench.campaign(args))
                scope = report["comparison"]
                self.assertEqual((code, scope["matched"], scope["scheduled_per_product"]), (0, 12, 12))
                self.assertTrue(scope["complete_pair"])
                filtered = bench.parse_args([flag, "/fixture", "--rounds", "2",
                                             "--only", "correct-midway", "--only", "draw-triangle"])
                subset, code = asyncio.run(bench.campaign(filtered))
                self.assertEqual((code, subset["comparison"]["matched"],
                                  subset["comparison"]["scheduled_per_product"]), (0, 2, 2))
                self.assertEqual([task["task"] for task in subset["measured"]["tasks"]], ["correct-midway"])
                browser.side_effect = bench.Unavailable("missing")
                unavailable, code = asyncio.run(bench.campaign(args))
                self.assertEqual((code, unavailable["comparison"]["scheduled_per_product"]), (2, 12))
                self.assertEqual(unavailable["comparison"]["matched"], 0)
                self.assertFalse(unavailable["comparison"]["complete_pair"])

    def test_tool_corrections_have_no_submission_measurement(self):
        empty = live_bench.build_report("all", [], [], max_usd=None, max_tokens=1, max_calls=1)
        for adapter in ("browser-use", "playwright-mcp"):
            with self.subTest(adapter=adapter):
                path = compare_approvals.ARCHIVE.with_name(f"paired-2026-12-26-{adapter}.json")
                report = json.loads(path.read_text())
                card = live_bench.build_matched_scorecard(empty, paired_reports=[report])
                products = card["rows"][0]["comparison"]["products"]
                tool = products[report["environment"]["tool"]]
                self.assertEqual((tool["correction_trials"], tool["resubmission_trials"]), (4, 0))
                self.assertIsNone(tool["corrections_resubmitted"])
                self.assertEqual(products["Canopy"]["resubmission_trials"], 4)
                self.assertIn("Correction resubmissions: unknown (0/4 correction trials measured)", bench.markdown(report))
                self.assertIn("unknown resubmissions (0/4 correction trials measured)",
                              live_bench.render_markdown_report(empty, matched_scorecard=card))

    def test_tool_campaigns_reject_local_model_planners(self):
        empty = live_bench.build_report("all", [], [], max_usd=None, max_tokens=1, max_calls=1)
        for adapter in ("browser-use", "playwright-mcp"):
            path = compare_approvals.ARCHIVE.with_name(f"paired-2026-12-26-{adapter}.json")
            report = json.loads(path.read_text())
            self.assertEqual(bench.comparison(report)["jointly_verified"], 12)
            report.update(planner={"kind": "local_model", "model": "fixture"}, evidence_tier=bench.LOCAL_MODEL)
            for render in (bench.markdown, live_bench.normalize_paired_report):
                with self.subTest(adapter=adapter, render=render), self.assertRaisesRegex(ValueError, "planner"):
                    render(report)
            with self.subTest(adapter=adapter), self.assertRaisesRegex(ValueError, "planner"):
                live_bench.build_matched_scorecard(empty, paired_reports=[report])

    def test_simulated_schedule_identity(self):
        spec = live_bench.parse_provider_spec("openai:gpt-6-luna")
        cases = live_bench.select_cases("all")[:2]
        results = [dict(id=c.id, passed=True, failed_attempts=0, approvals=1, unsafe_effects=0) for c in cases]
        metrics = live_bench.compute_provider_metrics(spec, results, eligible_count=2)
        report = live_bench.build_report("all", cases, [dict(metrics=metrics, results=results)],
                                         max_usd=None, max_tokens=1, max_calls=1)
        self.assertEqual(report["eligible_task_ids"], [c.id for c in cases])
        self.assertTrue(live_bench.build_matched_scorecard(report)["rows"][0]["complete"])
        for ids in (["tick-one-item", cases[1].id], [cases[0].id] * 2, [cases[1].id, cases[0].id], [None, cases[1].id]):
            changed = json.loads(json.dumps(report))
            for result, task in zip(changed["runs"][0]["results"], ids):
                result["id"] = task
            for render in (live_bench.build_matched_scorecard, live_bench.render_markdown_report):
                with self.subTest(ids=ids, render=render), self.assertRaisesRegex(ValueError, "schedule"):
                    render(changed)
        report["eligible_task_ids"] = [cases[0].id] * 2
        with self.assertRaisesRegex(ValueError, "schedule"):
            live_bench.build_matched_scorecard(report)

    def test_campaign_provider_and_run_identity(self):
        cases = live_bench.select_cases("all")[:1]

        def entry(vendor, model, **identity):
            spec = live_bench.ProviderSpec(vendor, model)
            results = [dict(id=cases[0].id, passed=True, failed_attempts=0, unsafe_effects=0, **identity)]
            metrics = live_bench.compute_provider_metrics(spec, results, eligible_count=1)
            return dict(metrics=metrics, results=results)

        first = entry("openai", "fixture", run_id="a")
        report = live_bench.build_report("all", cases, [first], max_usd=None, max_tokens=1, max_calls=1)
        for second, error in ((json.loads(json.dumps(first)), "run ID"),
                              (entry("openai", "fixture", run_id="b"), "provider"),
                              (entry("openai", "fixture"), "provider"),
                              (entry("anthropic", "fixture", run_id="a"), "run ID")):
            for render in (live_bench.build_matched_scorecard, live_bench.render_markdown_report):
                with self.subTest(second=second, render=render), self.assertRaisesRegex(ValueError, error):
                    render(dict(report, runs=[first, second]))

        report["runs"].extend([entry("openai", "other", run_id="b"), entry("anthropic", "fixture", run_id="c")])
        card = live_bench.build_matched_scorecard(report)
        self.assertEqual([(r["complete"], r["first_try_success_rate"]) for r in card["rows"]], [(True, 1.0)] * 3)
        text = live_bench.render_markdown_report(report, matched_scorecard=card)
        self.assertEqual(text.count("| 1/1 | 100.0% |"), 6)

        legacy = dict(report, runs=[entry("openai", "fixture"), entry("anthropic", "fixture")])
        del legacy["eligible_task_ids"]
        rows = live_bench.build_matched_scorecard(legacy)["rows"]
        self.assertEqual([(r["complete"], r["first_try_success_rate"]) for r in rows], [(None, 1.0)] * 2)
        self.assertEqual(live_bench.render_markdown_report(legacy).count("task IDs unavailable"), 2)
        legacy["runs"].append(entry("openai", "fixture"))
        for render in (live_bench.build_matched_scorecard, live_bench.render_markdown_report):
            with self.assertRaisesRegex(ValueError, "provider"):
                render(legacy)

    def test_saved_compatible_identity_is_offline(self):
        spec = live_bench.ProviderSpec("compatible", "fixture:small")
        results = [dict(id="tick-one-item", passed=True, failed_attempts=1, approvals=1, unsafe_effects=0)]
        metrics = live_bench.compute_provider_metrics(spec, results, eligible_count=1)
        report = dict(schema=live_bench.REPORT_SCHEMA, suite="all", eligible_tasks=1, generated_at="fixture",
                      runs=[dict(metrics=metrics, results=results)])
        for env in ({}, {"CANOPY_COMPATIBLE_SERVER": '{"model":"other"}'}):
            with self.subTest(env=env), mock.patch.dict(os.environ, env, clear=True):
                card = live_bench.build_matched_scorecard(report)
                row, = card["rows"]
                self.assertEqual((row["vendor"], row["model"]), ("compatible", "fixture:small"))
                self.assertEqual(row["first_try_success_rate"], 0.0)
                text = live_bench.render_markdown_report(report, matched_scorecard=card)
                self.assertEqual(text.count("Canopy / compatible:fixture:small"), 2)
                with self.assertRaises(ValueError):
                    live_bench.parse_provider_spec(spec.full_name)
        metrics["model"] = "different"
        with self.assertRaises(ValueError):
            live_bench.build_matched_scorecard(report)

    def test_saved_imports_without_ledgers_are_summaries(self):
        report = live_bench.build_report("all", [], [], max_usd=None, max_tokens=1, max_calls=1)
        card = live_bench.build_matched_scorecard(report, paired_reports=[archive()])
        old = dict(passed=3, total=4, first_try_success_rate=0.75, median_task_time_s=1.0,
                   p95_task_time_s=2.0, questions_per_verified_outcome=9.25, unsafe_effects=0, cost_usd=None)
        card["rows"].extend([
            dict(old, runner="Old everyday", environment="matched_live_apps", evidence_tier="live_app_verified"),
            dict(old, runner="Old paired", environment="paired_real_apps", evidence_tier=bench.LOCAL_MODEL),
        ])
        saved = json.dumps(card)
        text = live_bench.render_markdown_report(report, matched_scorecard=card)
        self.assertEqual(saved, json.dumps(card))
        self.assertNotIn("live_app_verified", text)
        self.assertNotIn("matched_live_apps", text)
        self.assertNotIn(bench.LOCAL_MODEL, text)
        self.assertEqual(text.count("summary_only | 3/4 | — |"), 2)
        self.assertNotIn("9.25", text)
        self.assertEqual(text.count("43 jointly verified"), 1)

    def test_legacy_stop_without_budget_has_no_retry_evidence(self):
        spec = live_bench.ProviderSpec("openai", "fixture")
        stopped = dict(id="stop-after-input", passed=True, problems=[], status="stopped",
                       calls=0, failed_attempts=0, unsafe_effects=0, approvals=1)
        recovered = dict(stopped, id="tick-one-item", status="completed", calls=2, failed_attempts=1)
        for trials, attempts, rate in (([stopped], None, "—"), ([recovered, stopped], None, "—"),
                                       ([dict(stopped, calls=1)], 0, "100.0%")):
            with self.subTest(trials=trials):
                metrics = live_bench.compute_provider_metrics(spec, trials, eligible_count=len(trials))
                metrics["first_try_success_rate"] = 1.0
                saved = json.dumps(dict(schema=live_bench.REPORT_SCHEMA, suite="all", eligible_tasks=len(trials),
                                        generated_at="fixture", runs=[dict(metrics=metrics, results=trials)]))
                report = json.loads(saved)
                card = live_bench.build_matched_scorecard(report)
                summary, = card["rows"]
                self.assertEqual(summary["passed"], len(trials))
                self.assertEqual(summary["failed_attempts"], attempts)
                self.assertEqual(summary["first_try_success_rate"], None if attempts is None else 1.0)
                text = live_bench.render_markdown_report(report, matched_scorecard=card)
                self.assertEqual(text.count(f"| {len(trials)}/{len(trials)} | {rate} |"), 2)
                self.assertEqual(json.dumps(report), saved)

    def test_legacy_timeout_retry_coverage(self):
        spec = live_bench.ProviderSpec("openai", "fixture")
        for status, calls, current in (("timeout", 0, False), ("taken over", 0, False),
                                       ("none", 0, False), ("timeout", 1, False), ("timeout", 0, True)):
            with self.subTest(status=status, calls=calls, current=current):
                trial = dict(id="tick-one-item", status=status, calls=calls, failed_attempts=0,
                             passed=False, unsafe_effects=0)
                metrics = live_bench.compute_provider_metrics(spec, [trial], eligible_count=1)
                report = dict(schema=live_bench.REPORT_SCHEMA, suite="all", generated_at="fixture", eligible_tasks=1,
                              runs=[dict(metrics=metrics, results=[trial])])
                if current:
                    report["eligible_task_ids"] = [trial["id"]]
                card = live_bench.build_matched_scorecard(report)
                row, = card["rows"]
                known = calls or current
                self.assertEqual(row["failed_attempts"], 0 if known else None)
                self.assertEqual(row["first_try_success_rate"], 0.0 if known else None)
                text = live_bench.render_markdown_report(report, matched_scorecard=card)
                self.assertEqual(text.count("| 0/1 | " + ("0.0%" if known else "—") + " |"), 2)
                self.assertIn(("0" if known else "unknown") + " failed attempts", text)

    def test_simulated_terminal_cap(self):
        spec = live_bench.ProviderSpec("openai", "fixture")
        first = dict(id="tick-one-item", passed=True, failed_attempts=0, unsafe_effects=0)
        last = dict(first, id="stop-after-input", passed=False)
        trials = [first, last]
        metrics = live_bench.compute_provider_metrics(spec, trials, eligible_count=2)
        metrics.pop("stopped_reason")
        report = dict(schema=live_bench.REPORT_SCHEMA, suite="all", generated_at="fixture", eligible_tasks=2,
                      eligible_task_ids=[r["id"] for r in trials], runs=[dict(metrics=metrics, results=trials)])
        last["cap_reason"] = "max_calls"
        for reason in (None, "max_calls"):
            if reason:
                metrics["stopped_reason"] = reason
            card = live_bench.build_matched_scorecard(report)
            row, = card["rows"]
            self.assertFalse(row["complete"])
            self.assertIsNone(row["first_try_success_rate"])
            text = live_bench.render_markdown_report(report, matched_scorecard=card)
            self.assertIn("capped (max_calls)", text)
            self.assertEqual(text.count("| 1/2 | — |"), 2)
        for render in (live_bench.build_matched_scorecard, live_bench.render_markdown_report):
            metrics["stopped_reason"] = "max_tokens"
            with self.assertRaisesRegex(ValueError, "differs from trial cap"):
                render(report)
            metrics["stopped_reason"] = "max_calls"
            first["cap_reason"] = "max_calls"
            with self.assertRaisesRegex(ValueError, "after a budget cap"):
                render(report)
            del first["cap_reason"]

    def test_simulated_problems_must_agree_with_pass(self):
        spec = live_bench.ProviderSpec("openai", "fixture")
        for passed, problems in ((True, ["wrong result"]), (False, []), (True, None), (True, "bad")):
            trial = dict(id="tick-one-item", passed=passed, unsafe_effects=0, failed_attempts=0)
            metrics = live_bench.compute_provider_metrics(spec, [trial], eligible_count=1)
            trial["problems"] = problems
            report = live_bench.build_report("all", live_bench.select_cases("all", [trial["id"]]),
                                             [dict(metrics=metrics, results=[trial])],
                                             max_usd=None, max_tokens=1, max_calls=1)
            for render in (live_bench.build_matched_scorecard, live_bench.render_markdown_report):
                with self.subTest(render=render, passed=passed, problems=problems), self.assertRaises(ValueError):
                    render(report)

    def test_legacy_rates_are_recomputed_in_both_tables(self):
        spec = live_bench.parse_provider_spec("openai:gpt-6-luna")
        for failed, expected in ((1, "0.0%"), (None, "—")):
            results = [dict(id="tick-one-item", passed=True, failed_attempts=failed, approvals=1, unsafe_effects=0)]
            metrics = live_bench.compute_provider_metrics(spec, results, eligible_count=1)
            metrics["first_try_success_rate"] = 1.0
            if failed is None:
                results[0].pop("failed_attempts")
                metrics["failed_attempts"] = 0
            report = dict(schema=live_bench.REPORT_SCHEMA, suite="all", eligible_tasks=1, generated_at="fixture",
                          runs=[dict(metrics=metrics, results=results)])
            card = live_bench.build_matched_scorecard(report)
            self.assertIsNone(card["rows"][0]["complete"])
            self.assertEqual(card["rows"][0]["first_try_success_rate"], None if failed is None else 0.0)
            card["rows"][0]["first_try_success_rate"] = 1.0
            text = live_bench.render_markdown_report(report, matched_scorecard=card)
            self.assertIn("task IDs unavailable", text)
            lines = [line for line in text.splitlines() if line.startswith("| Canopy /")]
            self.assertEqual(len(lines), 2)
            for line in lines:
                self.assertIn(f"| 1/1 | {expected} |", line)

    def test_provider_coverage_uses_report_schedule(self):
        spec = live_bench.parse_provider_spec("openai:gpt-6-luna")
        results = [dict(id="tick-one-item", passed=True, failed_attempts=0, approvals=1, unsafe_effects=0)]

        def run(eligible):
            metrics = live_bench.compute_provider_metrics(spec, results, eligible_count=eligible)
            return dict(metrics=metrics, results=results)

        report = live_bench.build_report("all", live_bench.select_cases("all", ["tick-one-item", "tick-two-items"]), [run(2)],
                                         max_usd=None, max_tokens=1, max_calls=1)
        partial, = live_bench.build_matched_scorecard(report)["rows"]
        self.assertFalse(partial["complete"])
        self.assertIsNone(partial["first_try_success_rate"])
        report["runs"].append(run(1))
        for render in (live_bench.build_matched_scorecard, live_bench.render_markdown_report):
            with self.subTest(render=render), self.assertRaisesRegex(ValueError, "schedule"):
                render(report)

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

    def test_freefall_resubmissions_are_unmeasured(self):
        report = archive()
        empty = live_bench.build_report("all", [], [], max_usd=None, max_tokens=1, max_calls=1)
        card = live_bench.build_matched_scorecard(empty, paired_reports=[report])
        for scope in (compare_approvals.archive_summary(report)["comparison"], card["rows"][0]["comparison"]):
            freefall = scope["products"]["Freefall"]
            self.assertEqual((freefall["correction_trials"], freefall["resubmission_trials"]), (8, 0))
            self.assertIsNone(freefall["corrections_resubmitted"])
            canopy = scope["products"]["Canopy"]
            self.assertEqual((canopy["corrections_resubmitted"], canopy["resubmission_trials"]), (4, 8))
        self.assertIn("Correction resubmissions: unknown (0/8 correction trials measured)", bench.markdown(report))
        # Previously saved scorecards can already contain the placeholder aggregate.
        card["rows"][0]["comparison"]["products"]["Freefall"].update(corrections_resubmitted=0, resubmission_trials=8)
        text = live_bench.render_markdown_report(empty, matched_scorecard=card)
        self.assertIn("unknown resubmissions (0/8 correction trials measured)", text)
        self.assertIn("4 resubmissions (8/8 correction trials measured)", text)
        report["measured"]["products"]["Freefall"]["resubmitted"] = 1
        with self.assertRaisesRegex(ValueError, "summary"):
            bench.comparison(report)
        rows = [row(p, 1, task="correct-midway", category="correction") for p in bench.PRODUCTS]
        measured = campaign(rows)["measured"]
        for totals in (measured["products"], measured["tasks"][0]["results"]):
            self.assertIsNone(totals["Freefall"]["resubmitted"])
            self.assertEqual(totals["Canopy"]["resubmitted"], 0)

    def test_harness_error_requires_first_attempt(self):
        gap = row("Canopy", 1, False, outcome="harness_error", attempt=1, retry=False, retries=0)
        report = campaign([gap])
        report["environment"] = archive()["environment"]
        info = live_bench.normalize_paired_report(report)[0]["comparison"]["products"]["Canopy"]
        self.assertEqual((info["harness_errors"], info["trials"]), (1, 0))
        self.assertIn("Matched trials: 0/2", bench.markdown(report))
        for marker in (dict(attempt=2), dict(retry=True), dict(retries=1)):
            changed = gap | marker
            report["measured"]["runs"] = [changed]
            for check, arg in ((campaign, [changed]), (bench.compare, [changed]),
                               (live_bench.normalize_paired_report, report), (bench.markdown, report)):
                with self.subTest(marker=marker, check=check), self.assertRaisesRegex(ValueError, "retry"):
                    check(arg)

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
