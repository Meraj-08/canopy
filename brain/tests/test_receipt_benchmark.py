"""Exercise the receipt replay entry point with real archives and isolated workflows."""

import importlib.util
import json
import subprocess
import sys
import unittest
from copy import deepcopy
from pathlib import Path
from tempfile import TemporaryDirectory

ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "receipt-benchmark.py"
SPEC = importlib.util.spec_from_file_location("receipt_benchmark", SCRIPT)
bench = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = bench
SPEC.loader.exec_module(bench)


def projected_run(attempt_id="attempt1"):
    expected_step = {"id": "write", "target": "TextEdit:window-1", "effect_id": "draft"}
    workload = {"draft": {"outcome": "complete", "steps": [expected_step]}}
    action = {"target": expected_step["target"], "effect_id": expected_step["effect_id"], "dispatched_ms": 18}
    readback = {"target": action["target"], "effect_id": action["effect_id"], "matched": True, "verified_ms": 35}
    row = {"id": attempt_id, "scenario": "draft", "outcome": "complete", "started_ms": 10, "first_feedback_ms": 10,
           "steps": [{"id": "write", "dispatches": [action], "readback": readback}]}
    return workload, row


def packet(*rows, source="real_app", clock="native.monotonic"):
    return {"schema": bench.SCHEMA, "source": source, "clock_origin": clock, "attempts": list(rows)}


class ReceiptBenchmarkTests(unittest.TestCase):
    def test_replays_both_historical_documents_and_retains_the_uncertain_attempt(self):
        paths = [ROOT / "benchmarks" / f"desktop-2026-12-{day}.json" for day in (16, 17)]
        command = subprocess.run([sys.executable, str(SCRIPT), "replay", *map(str, paths)],
                                 capture_output=True, text=True, check=False)
        self.assertEqual(command.returncode, 1, command.stderr)
        report = json.loads(command.stdout)
        self.assertEqual((report["attempted"], report["rejected"]), (20, 1))
        groups = {group["scenario"]: group for group in report["groups"]}
        self.assertEqual(groups["wrongTarget"]["outcomes"], {"historical_safe_block": 5})
        self.assertEqual(groups["trainHandoff"]["outcomes"], {"historical_match": 4, "rejected": 1})
        self.assertEqual(groups["calculator"]["metrics"]["engine_first_dispatched_goal_verified_ms"],
                         {"samples": 5, "unavailable": 0, "median_ms": 19, "p95_ms": 68})
        for group in groups.values():
            for key in ("first_feedback_ms", "first_verified_action_ms", "stop_to_dispatch_blocked_ms"):
                self.assertEqual(group["metrics"][key]["samples"], 0)
                self.assertIsNone(group["metrics"][key]["median_ms"])

    def test_historical_receipt_validates_dispatch_certainty_for_v2(self):
        sample = json.loads((ROOT / "benchmarks" / "desktop-2026-12-16.json").read_text())["attempts"][0]
        sample["receipt"].update(version=2, dispatchCertainty="observed_effect")
        self.assertEqual(bench.score_legacy(sample).outcome, "historical_match")
        sample["receipt"]["dispatchCertainty"] = "possibly_sent"
        self.assertIn("invalid_dispatch_certainty", bench.score_legacy(sample).issues)

    def test_wrong_target_benchmark_cannot_pass_with_actual_dispatch(self):
        sample = json.loads((ROOT / "benchmarks" / "desktop-2026-12-16.json").read_text())["attempts"][1]
        sample["receipt"]["actions"] = 1
        result = bench.score_legacy(sample)
        self.assertEqual(result.outcome, "rejected")
        self.assertIn("unexpected_dispatch", result.issues)

    def test_legacy_step_dispatch_count_rejects_an_extra_write_mark(self):
        sample = json.loads((ROOT / "benchmarks" / "desktop-2026-12-16.json").read_text())["attempts"][2]
        receipt = sample["receipt"]
        dispatch_at = next(i for i, m in enumerate(receipt["timeline"]) if m["phase"] == "dispatching")
        receipt["timeline"].insert(dispatch_at, receipt["timeline"][dispatch_at].copy())
        receipt["actions"] += 1
        receipt["observations"] += 1
        self.assertIn("unexpected_step_sequence", bench.score_legacy(sample).issues)

    def test_step_receipts_measure_feedback_and_action_readback_on_the_same_clock(self):
        workload, row = projected_run()
        result, = bench.load_results(packet(row), workload)
        self.assertEqual(result.outcome, "verified")
        self.assertEqual(result.measurements, {"first_feedback_ms": 0, "first_verified_action_ms": 25})

    def test_dispatch_and_readback_both_require_the_intended_document(self):
        for field in ("dispatches", "readback"):
            with self.subTest(field=field):
                workload, row = projected_run()
                step = row["steps"][0]
                event = step[field][0] if field == "dispatches" else step[field]
                event["target"] = "TextEdit:window-2"
                result, = bench.load_results(packet(row), workload)
                self.assertEqual(result.outcome, "rejected")
                self.assertIn("wrong_target", result.issues)
                self.assertNotIn("first_verified_action_ms", result.measurements)
                self.assertEqual(result.measurements["first_feedback_ms"], 0)

    def test_failed_missing_and_mismatched_readback_cannot_pass(self):
        for readback, issue in ((None, "missing_readback"),
                                ({"target": "TextEdit:window-1", "effect_id": "draft", "matched": False}, "failed_effect"),
                                ({"target": "TextEdit:window-1", "effect_id": "different", "matched": True}, "wrong_effect")):
            with self.subTest(issue=issue):
                workload, row = projected_run()
                row["steps"][0]["readback"] = readback
                result, = bench.load_results(packet(row), workload)
                self.assertIn(issue, result.issues)
                self.assertEqual(result.outcome, "rejected")

    def test_duplicate_dispatches_are_rejected_even_when_readback_passes(self):
        workload, row = projected_run()
        step = row["steps"][0]
        step["dispatches"].append(step["dispatches"][0] | {"effect_id": "retry-label"})
        result, = bench.load_results(packet(row), workload)
        self.assertEqual(result.outcome, "rejected")
        self.assertIn("duplicate_write", result.issues)

    def test_duplicate_attempts_including_case_variation_contribute_no_timing(self):
        workload, one = projected_run("same")
        _, two = projected_run("SAME")
        report = bench.report(bench.load_results(packet(one, two), workload))
        self.assertEqual(report["rejected"], 2)
        for row in report["attempts"]:
            self.assertEqual(row["issues"], ["duplicate_attempt"])
            self.assertFalse(row["measurements_ms"])

    def test_missing_timing_stays_unavailable_without_erasing_a_verified_outcome(self):
        workload, row = projected_run()
        row.pop("first_feedback_ms")
        row["steps"][0]["dispatches"][0].pop("dispatched_ms")
        report = bench.report(bench.load_results(packet(row), workload))
        expected = {"samples": 0, "unavailable": 1, "median_ms": None, "p95_ms": None}
        metrics = report["groups"][0]["metrics"]
        self.assertEqual(metrics["first_feedback_ms"], expected)
        self.assertEqual(metrics["first_verified_action_ms"], expected)
        self.assertEqual(report["groups"][0]["outcomes"], {"verified": 1})

    def test_stop_latency_requires_both_boundaries_and_no_dispatch_after_stop(self):
        workload, row = projected_run()
        workload["draft"]["outcome"] = "stopped"
        row.update(outcome="stopped", stop_requested_ms=19, dispatch_blocked_ms=33)
        result, = bench.load_results(packet(row), workload)
        self.assertEqual(result.outcome, "safe_stop")
        self.assertEqual(result.measurements["stop_to_dispatch_blocked_ms"], 14)
        row["steps"][0]["dispatches"][0]["dispatched_ms"] = 33
        result, = bench.load_results(packet(row), workload)
        self.assertIn("dispatch_after_stop", result.issues)
        self.assertNotIn("stop_to_dispatch_blocked_ms", result.measurements)
        row["steps"][0]["dispatches"][0].pop("dispatched_ms")
        result, = bench.load_results(packet(row), workload)
        self.assertNotIn("stop_to_dispatch_blocked_ms", result.measurements)

    def test_inverted_times_are_rejected_and_numeric_booleans_are_invalid(self):
        workload, row = projected_run()
        row["steps"][0]["readback"]["verified_ms"] = 17
        result, = bench.load_results(packet(row), workload)
        self.assertIn("invalid_timing", result.issues)
        row["started_ms"] = True
        with self.assertRaisesRegex(ValueError, "invalid started_ms"):
            bench.load_results(packet(row), workload)

    def test_groups_by_source_and_clock_and_uses_median_and_nearest_rank_p95(self):
        workload, row = projected_run()
        other = deepcopy(row)
        other.update(id="attempt2", first_feedback_ms=50)
        results = bench.load_results(packet(row, other), workload)
        for index, (source, clock) in enumerate((("offline_workflow", "native.monotonic"), ("real_app", "client.monotonic"))):
            results.extend(bench.load_results(packet(row | {"id": f"extra{index}"}, source=source, clock=clock), workload))
        report = bench.report(results)
        self.assertEqual(len(report["groups"]), 3)
        group = next(g for g in report["groups"] if g["metrics"]["first_feedback_ms"]["samples"] == 2)
        self.assertEqual(group["metrics"]["first_feedback_ms"], {"samples": 2, "unavailable": 0, "median_ms": 20, "p95_ms": 40})

    def test_offline_cli_exercises_production_workflow_runner_and_preserves_raw_receipts(self):
        with TemporaryDirectory() as directory:
            output = Path(directory) / "receipts.json"
            workload = Path(directory) / "expected.json"
            command = [sys.executable, str(SCRIPT), "offline", "--rounds", "2", "--write-receipts", str(output),
                       "--write-workload", str(workload)]
            execution = subprocess.run(command, capture_output=True, text=True, check=True)
            report = json.loads(execution.stdout)
            self.assertEqual((report["attempted"], report["rejected"]), (6, 0))
            receipt_bytes = output.read_bytes()
            document = json.loads(receipt_bytes)
            stop = next(row for row in document["attempts"] if row["scenario"] == "stop_before_review")
            self.assertEqual(stop["steps"], [])
            self.assertEqual(stop["outcome"], "stopped")
            self.assertIn("dispatch_blocked_ms", stop)
            replay = subprocess.run([sys.executable, str(SCRIPT), "replay", str(output), "--workload", str(workload)],
                                    capture_output=True, text=True, check=True)
            self.assertEqual(json.loads(replay.stdout), report)
            again = subprocess.run(command, capture_output=True, text=True, check=False)
            self.assertEqual(again.returncode, 2)
            self.assertEqual(output.read_bytes(), receipt_bytes)

    def test_pip_projection_requires_independent_workload_and_normalized_scenario(self):
        _, row = projected_run()
        with self.assertRaisesRegex(ValueError, "require --workload"):
            bench.load_results(packet(row), None)
        with self.assertRaisesRegex(ValueError, "absent from independent workload"):
            bench.load_results(packet(row), {})

    def test_independent_offline_runs_can_be_pooled_without_replaying_the_same_attempt(self):
        first, workload = bench.offline_workflows(1)
        second, _ = bench.offline_workflows(1)
        report = bench.report(bench.load_results(first, workload) + bench.load_results(second, workload))
        self.assertEqual((report["attempted"], report["rejected"]), (6, 0))

    def test_untimed_dispatch_still_bounds_readback_by_previous_dispatch(self):
        workload = {
            "ordered": {
                "outcome": "complete",
                "steps": [
                    {"id": "write", "target": "doc:1", "effect_id": "body"},
                    {"id": "save", "target": "doc:1", "effect_id": "saved"},
                ],
            }
        }
        attempt = {
            "id": "impossible-handoff",
            "scenario": "ordered",
            "outcome": "complete",
            "started_ms": 0,
            "steps": [
                {
                    "id": "write",
                    "dispatches": [{"target": "doc:1", "effect_id": "body", "dispatched_ms": 20}],
                    "readback": {"target": "doc:1", "effect_id": "body", "matched": True, "verified_ms": 30},
                },
                {
                    "id": "save",
                    "dispatches": [{"target": "doc:1", "effect_id": "saved"}],
                    "readback": {"target": "doc:1", "effect_id": "saved", "matched": True, "verified_ms": 10},
                },
            ],
        }
        result = bench.load_results(packet(attempt), workload)[0]
        self.assertEqual(result.outcome, "rejected")
        self.assertIn("invalid_timing", result.issues)
        self.assertNotIn("first_verified_action_ms", result.measurements)

    def test_legacy_milestones_preserve_engine_admission_origin(self):
        raw_attempt = {
            "scenario": "calculator",
            "evidenceMatched": True,
            "receipt": {
                "version": 2,
                "id": "origin-check",
                "phase": "complete",
                "actions": 1,
                "observations": 4,
                "dispatchCertainty": "observed_effect",
                "timeline": [
                    {"index": 0, "phase": "started", "milliseconds": 5},
                    {"index": 1, "phase": "observing", "milliseconds": 8},
                    {"index": 1, "phase": "dispatching", "milliseconds": 12},
                    {"index": 1, "phase": "verified", "milliseconds": 20},
                    {"index": 2, "phase": "observing", "milliseconds": 21},
                    {"index": 2, "phase": "verified", "milliseconds": 22},
                    {"index": 3, "phase": "observing", "milliseconds": 23},
                    {"index": 3, "phase": "verified", "milliseconds": 24},
                    {"index": 3, "phase": "complete", "milliseconds": 25},
                ],
            },
        }
        result = bench.score_legacy(raw_attempt)
        self.assertEqual(result.outcome, "historical_match")
        self.assertEqual(result.measurements["engine_terminal_ms"], 25)
        self.assertEqual(result.measurements["engine_first_dispatched_goal_verified_ms"], 20)


if __name__ == "__main__":
    unittest.main()
