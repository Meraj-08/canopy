"""Focused offline tests for latency replay, milestone stats, mixed-clock rejection, and CLI."""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "brain" / "src"))

from canopy_brain.telemetry import (  # noqa: E402
    ClockSample,
    ComparabilityError,
    TelemetryRecorder,
    compare_reports,
    compute_milestone_ms,
    redact_text,
    validate_comparability,
)

FIXTURES = Path(__file__).resolve().parent / "fixtures" / "latency"
SCRIPT = ROOT / "scripts" / "latency-replay.py"


class TestLatencyReplayCore(unittest.TestCase):
    def test_first_action_target_counts_only_measured_samples(self) -> None:
        def sample(name: str, effect_ms: int | None) -> ClockSample:
            marks = {"admission": 0} | ({} if effect_ms is None else {"observed_effect": effect_ms * 1_000_000})
            return ClockSample(name, "scroll", "drive", "fake", True, goal_id=name,
                               clock_origin="brain.monotonic", boundaries_ns=marks)

        recorder = TelemetryRecorder()
        for item in (sample("a", 900), sample("b", 1500), sample("c", 1501), sample("d", None)):
            recorder.record(item)
        milestones = recorder.replay_report()["milestones"]
        action = milestones["time_to_first_ack_action_ms"]
        self.assertEqual((action["budget_ms"], action["within_budget_count"], action["sample_count"],
                          action["missing_count"]), (1500.0, 2, 3, 1))
        self.assertIsNone(milestones["time_to_visible_response_ms"]["budget_ms"])
        self.assertIsNone(milestones["time_to_visible_response_ms"]["within_budget_count"])

    def test_milestones_distinguish_model_output_commit_ack_and_visible_response(self) -> None:
        rec = TelemetryRecorder.load_path(FIXTURES / "valid_run.jsonl", strict=True)
        report = rec.replay_report(strict_clocks=True, redact_secrets=True)

        self.assertEqual(report["clock_origin"], "brain.monotonic")
        self.assertTrue(report["comparability"]["ok"])
        self.assertEqual(report["summary"]["count"], 4)
        self.assertEqual(report["summary"]["passed"], 3)
        self.assertEqual(report["summary"]["failed_count"], 1)

        ms = report["milestones"]
        # Instant command has no first_model_output -> 3 measured, 1 missing (NOT 0!)
        self.assertEqual(ms["time_to_first_model_output_ms"]["sample_count"], 3)
        self.assertEqual(ms["time_to_first_model_output_ms"]["missing_count"], 1)
        # Denied command has no native_commit or observed_effect -> 3 measured, 1 missing
        self.assertEqual(ms["time_to_native_commit_ms"]["sample_count"], 3)
        self.assertEqual(ms["time_to_native_commit_ms"]["missing_count"], 1)
        self.assertEqual(ms["time_to_first_ack_action_ms"]["sample_count"], 3)
        self.assertEqual(ms["time_to_first_ack_action_ms"]["missing_count"], 1)
        # All 4 commands reached visible_response
        self.assertEqual(ms["time_to_visible_response_ms"]["sample_count"], 4)
        self.assertEqual(ms["time_to_visible_response_ms"]["missing_count"], 0)

        # First ack action: [24, 468, 578] -> p50=468.0, p95=578.0
        self.assertEqual(ms["time_to_first_ack_action_ms"]["p50_ms"], 468.0)
        self.assertEqual(ms["time_to_first_ack_action_ms"]["p95_ms"], 578.0)
        # Native commit is strictly earlier than ack action: [6, 448, 556] -> p50=448.0
        self.assertEqual(ms["time_to_native_commit_ms"]["p50_ms"], 448.0)
        # First model output: [259, 312, 410] -> p50=312.0, p95=410.0
        self.assertEqual(ms["time_to_first_model_output_ms"]["p50_ms"], 312.0)
        self.assertEqual(ms["time_to_first_model_output_ms"]["p95_ms"], 410.0)
        # Measured 0.0ms snapshot_ms on instant command is preserved, not dropped
        self.assertEqual(report["spans"]["snapshot_ms"]["sample_count"], 4)
        self.assertEqual(report["spans"]["snapshot_ms"]["missing_count"], 0)
        self.assertEqual(report["samples"][0]["spans_ms"]["snapshot_ms"], 0.0)

    def test_missing_and_inverted_boundaries_return_none(self) -> None:
        missing = ClockSample(
            cmd_id="m1", command="noop", mode="dry-run", provider="local", ok=True,
            clock_origin="brain.monotonic", boundaries_ns={"admission": 1000},
        )
        inverted = ClockSample(
            cmd_id="m2", command="noop", mode="dry-run", provider="local", ok=True,
            clock_origin="brain.monotonic", boundaries_ns={"admission": 2000, "observed_effect": 1000},
        )
        self.assertIsNone(compute_milestone_ms(missing, "time_to_first_ack_action_ms"))
        self.assertIsNone(compute_milestone_ms(inverted, "time_to_first_ack_action_ms"))

    def test_mixed_clock_origins_and_incomparable_axes_rejected(self) -> None:
        mixed = TelemetryRecorder.load_path(FIXTURES / "mixed_clocks.jsonl", strict=True)
        issues = validate_comparability(mixed.samples, require_clock_origin=True)
        self.assertTrue(any("mixed_clock_origins" in i for i in issues))
        with self.assertRaises(ComparabilityError):
            mixed.replay_report(strict_clocks=True)

        # Mixed routes rejected when allow_mixed_routes=False
        valid = TelemetryRecorder.load_path(FIXTURES / "valid_run.jsonl", strict=True)
        with self.assertRaises(ComparabilityError):
            valid.replay_report(strict_clocks=True, allow_mixed_routes=False)

        # Missing clock_origin rejected when strict_clocks=True
        legacy = TelemetryRecorder()
        legacy.record(ClockSample(
            cmd_id="l1", command="scroll", mode="drive", provider="instant:local",
            ok=True, clock_origin=None, observation_ms=5.0,
        ))
        with self.assertRaises(ComparabilityError):
            legacy.replay_report(strict_clocks=True)

    def test_secrets_are_redacted_and_raw_text_omitted_by_default(self) -> None:
        raw = (
            "Authorization: Bearer abcdef1234567890 key=sk-proj-secretvalue1234567890 "
            'OPENAI_API_KEY=mysecret99 PASSWORD="example value" TOKEN=\'abc 123\''
        )
        cleaned = redact_text(raw)
        self.assertNotIn("abcdef1234567890", cleaned)
        self.assertNotIn("sk-proj-secretvalue1234567890", cleaned)
        self.assertNotIn("mysecret99", cleaned)
        self.assertNotIn("example value", cleaned)
        self.assertNotIn("abc 123", cleaned)
        self.assertIn("[REDACTED]", cleaned)

        rec = TelemetryRecorder.load_path(FIXTURES / "valid_run.jsonl", strict=True)
        # Default: raw command text omitted entirely
        default_table = rec.format_latency_report(strict_clocks=True)
        self.assertNotIn("sk-proj-secretvalue1234567890", default_table)
        self.assertNotIn("scroll down", default_table)
        self.assertIn("[omitted]", default_table)

        # Opt-in include_raw_text=True: still redacts secrets
        table = rec.format_latency_report(strict_clocks=True, redact_secrets=True, include_raw_text=True)
        self.assertNotIn("sk-proj-secretvalue1234567890", table)
        self.assertIn("[REDACTED]", table)

    def test_summary_clock_origin_matches_sample_origin(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "client_only.jsonl"
            lines = (FIXTURES / "mixed_clocks.jsonl").read_text(encoding="utf-8").splitlines()
            p.write_text(lines[1] + "\n", encoding="utf-8")
            rec = TelemetryRecorder.load_path(p, strict=True)
            report = rec.replay_report(strict_clocks=True)
            self.assertEqual(report["clock_origin"], "client.monotonic")
            self.assertEqual(report["summary"]["clock_origin"], "client.monotonic")

    def test_multi_step_plan_aggregates_first_action_once_per_goal_admission(self) -> None:
        rec = TelemetryRecorder()
        adm_ns = 1_000_000_000
        # Two steps sharing the same goal_id and admission timestamp, with advancing observation revisions
        rec.record(ClockSample(
            cmd_id="s1", command="step 1", mode="drive", provider="fake:demo", ok=True,
            goal_id="g_plan", revision=1, attempt_id="a1",
            clock_origin="brain.monotonic", route="planner:fake:demo",
            boundaries_ns={"admission": adm_ns, "observed_effect": adm_ns + 20_000_000},
        ))
        rec.record(ClockSample(
            cmd_id="s2", command="step 2", mode="drive", provider="fake:demo", ok=True,
            goal_id="g_plan", revision=2, attempt_id="a2",
            clock_origin="brain.monotonic", route="planner:fake:demo",
            boundaries_ns={"admission": adm_ns, "observed_effect": adm_ns + 200_000_000},
        ))
        # A third step on the same plan with missing observed_effect does not add a missing count
        rec.record(ClockSample(
            cmd_id="s3", command="step 3", mode="drive", provider="fake:demo", ok=False,
            goal_id="g_plan", revision=3, attempt_id="a3",
            clock_origin="brain.monotonic", route="planner:fake:demo",
            boundaries_ns={"admission": adm_ns},
        ))
        # Same goal_id with a NEW admission timestamp (separate turn/retry) stays separate
        rec.record(ClockSample(
            cmd_id="r1", command="retry", mode="drive", provider="fake:demo", ok=True,
            goal_id="g_plan", revision=4, attempt_id="a4",
            clock_origin="brain.monotonic", route="planner:fake:demo",
            boundaries_ns={"admission": adm_ns + 500_000_000, "observed_effect": adm_ns + 560_000_000},
        ))
        # Independent sample without goal_id stays separate
        rec.record(ClockSample(
            cmd_id="ind1", command="solo", mode="drive", provider="fake:demo", ok=True,
            goal_id=None, revision=None, attempt_id=None,
            clock_origin="brain.monotonic", route="planner:fake:demo",
            boundaries_ns={"admission": adm_ns, "observed_effect": adm_ns + 100_000_000},
        ))
        report = rec.replay_report(strict_clocks=True)
        top_ack = report["milestones"]["time_to_first_ack_action_ms"]
        route_ack = report["by_route"]["planner:fake:demo"]["milestones"]["time_to_first_ack_action_ms"]
        # Grouped values are [20.0, 60.0, 100.0] -> count=3, missing=0, p50=60.0, p95=100.0 (NOT 200.0!)
        for stats in (top_ack, route_ack):
            self.assertEqual(stats["sample_count"], 3)
            self.assertEqual(stats["missing_count"], 0)
            self.assertEqual(stats["p50_ms"], 60.0)
            self.assertEqual(stats["p95_ms"], 100.0)

    def test_negative_stage_durations_normalized_to_none_on_load(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "neg_span.jsonl"
            rows = [
                {
                    "cmd_id": "n1", "command": "x", "mode": "drive", "provider": "local", "ok": True,
                    "clock_origin": "brain.monotonic", "route": "instant",
                    "spans_ms": {"snapshot_ms": -5.0}, "observation_ms": -5.0,
                },
                {
                    "cmd_id": "z1", "command": "y", "mode": "drive", "provider": "local", "ok": True,
                    "clock_origin": "brain.monotonic", "route": "instant",
                    "spans_ms": {"snapshot_ms": 0.0}, "observation_ms": 0.0,
                },
            ]
            p.write_text("\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8")
            rec = TelemetryRecorder.load_path(p, strict=True)
            report = rec.replay_report(strict_clocks=True)
            snap = report["spans"]["snapshot_ms"]
            self.assertEqual(snap["sample_count"], 1)
            self.assertEqual(snap["missing_count"], 1)
            self.assertEqual(snap["p50_ms"], 0.0)
            self.assertEqual(snap["p95_ms"], 0.0)
            self.assertIsNone(report["samples"][0]["spans_ms"]["snapshot_ms"])
            self.assertIsNone(report["samples"][0]["observation_ms"])
            self.assertEqual(report["samples"][1]["spans_ms"]["snapshot_ms"], 0.0)

    def test_compare_reports_computes_deltas_and_rejects_mixed_clocks(self) -> None:
        base = TelemetryRecorder.load_path(FIXTURES / "valid_run.jsonl", strict=True).replay_report()
        cand = TelemetryRecorder.load_path(FIXTURES / "candidate_compare.jsonl", strict=True).replay_report()
        diff = compare_reports(base, cand)
        self.assertEqual(diff["clock_origin"], "brain.monotonic")
        ack = diff["milestones"]["time_to_first_ack_action_ms"]
        self.assertEqual(ack["baseline_p50_ms"], 468.0)
        self.assertEqual(ack["candidate_p50_ms"], 389.0)
        self.assertEqual(ack["delta_p50_ms"], -79.0)

        other = dict(cand)
        other["clock_origin"] = "client.monotonic"
        with self.assertRaises(ComparabilityError):
            compare_reports(base, other)

    def test_load_path_reads_directory_and_rejects_malformed_json(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            lines = (FIXTURES / "valid_run.jsonl").read_text(encoding="utf-8").splitlines()
            (d / "part1.jsonl").write_text("\n".join(lines[:2]) + "\n", encoding="utf-8")
            (d / "part2.jsonl").write_text("\n".join(lines[2:]) + "\n", encoding="utf-8")
            rec = TelemetryRecorder.load_path(d, strict=True)
            self.assertEqual(len(rec.samples), 4)

            bad = d / "bad.jsonl"
            bad.write_text("{not-json\n", encoding="utf-8")
            with self.assertRaises(ValueError):
                TelemetryRecorder.load_path(bad, strict=True)

            null_spans = d / "null_spans.jsonl"
            null_spans.write_text(
                json.dumps({"cmd_id": "n1", "command": "x", "mode": "drive", "provider": "local", "ok": True,
                            "clock_origin": "brain.monotonic", "spans_ms": None}) + "\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(ValueError, "null_spans.jsonl:1.*spans_ms"):
                TelemetryRecorder.load_path(null_spans, strict=True)

            bad_interval = d / "bad_interval.jsonl"
            bad_interval.write_text(
                json.dumps({"cmd_id": "n2", "command": "x", "mode": "drive", "provider": "local", "ok": True,
                            "clock_origin": "brain.monotonic", "intervals_ms": [[1.0]]}) + "\n",
                encoding="utf-8",
            )
            with self.assertRaisesRegex(ValueError, "bad_interval.jsonl:1.*intervals_ms"):
                TelemetryRecorder.load_path(bad_interval, strict=True)


class TestLatencyReplayCLI(unittest.TestCase):
    def _run(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            capture_output=True,
            text=True,
            check=False,
        )

    def test_replay_json_and_text_and_mixed_clock_exit_code(self) -> None:
        ok_proc = self._run("replay", str(FIXTURES / "valid_run.jsonl"), "--format", "json")
        self.assertEqual(ok_proc.returncode, 0, ok_proc.stderr)
        data = json.loads(ok_proc.stdout)
        self.assertEqual(data["milestones"]["time_to_first_ack_action_ms"]["sample_count"], 3)
        self.assertNotIn("sk-proj-secretvalue1234567890", ok_proc.stdout)

        txt_proc = self._run("replay", str(FIXTURES / "valid_run.jsonl"))
        self.assertEqual(txt_proc.returncode, 0, txt_proc.stderr)
        self.assertIn("time_to_first_ack_action_ms", txt_proc.stdout)
        self.assertIn("time_to_first_model_output_ms", txt_proc.stdout)
        self.assertIn("time_to_visible_response_ms", txt_proc.stdout)
        self.assertNotIn("sk-proj-secretvalue1234567890", txt_proc.stdout)

        bad_proc = self._run("replay", str(FIXTURES / "mixed_clocks.jsonl"))
        self.assertEqual(bad_proc.returncode, 2)
        self.assertIn("mixed_clock_origins", bad_proc.stderr)

        # --allow-missing-clock must STILL reject mixed clock origins
        still_bad = self._run("replay", str(FIXTURES / "mixed_clocks.jsonl"), "--allow-missing-clock")
        self.assertEqual(still_bad.returncode, 2)
        self.assertIn("mixed_clock_origins", still_bad.stderr)

        # Opt-in --include-command still redacts quoted secrets and short bearer tokens
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp) / "quoted.jsonl"
            p.write_text(
                json.dumps({
                    "cmd_id": "q1",
                    "command": 'login Authorization: Bearer abc12345 PASSWORD="example value" TOKEN=\'abc 123\'',
                    "mode": "drive",
                    "provider": "fake:demo",
                    "ok": False,
                    "failed_reason": 'TOKEN="secret phrase"',
                    "clock_origin": "brain.monotonic",
                }) + "\n",
                encoding="utf-8",
            )
            opt_in = self._run("replay", str(p), "--include-command", "--format", "json")
            self.assertEqual(opt_in.returncode, 0, opt_in.stderr)
            self.assertNotIn("abc12345", opt_in.stdout)
            self.assertNotIn("example value", opt_in.stdout)
            self.assertNotIn("abc 123", opt_in.stdout)
            self.assertNotIn("secret phrase", opt_in.stdout)
            self.assertIn("[REDACTED]", opt_in.stdout)

            p_bearer = Path(tmp) / "bearer.jsonl"
            p_bearer.write_text(
                json.dumps({
                    "cmd_id": "b1",
                    "command": "Authorization: Bearer abc12345",
                    "mode": "drive",
                    "provider": "fake:demo",
                    "ok": False,
                    "clock_origin": "brain.monotonic",
                }) + "\n",
                encoding="utf-8",
            )
            opt_in_txt = self._run("replay", str(p_bearer), "--include-command")
            self.assertEqual(opt_in_txt.returncode, 0, opt_in_txt.stderr)
            self.assertNotIn("abc12345", opt_in_txt.stdout)
            self.assertIn("[REDACTED]", opt_in_txt.stdout)

            # Malformed null spans exits 2 with file:line instead of AttributeError
            bad_spans = Path(tmp) / "null_spans.jsonl"
            bad_spans.write_text(
                json.dumps({"cmd_id": "s1", "command": "x", "mode": "drive", "provider": "local", "ok": True,
                            "clock_origin": "brain.monotonic", "spans_ms": None}) + "\n",
                encoding="utf-8",
            )
            bad_spans_proc = self._run("replay", str(bad_spans))
            self.assertEqual(bad_spans_proc.returncode, 2)
            self.assertIn("null_spans.jsonl:1", bad_spans_proc.stderr)

    def test_compare_and_offline_bench_cli(self) -> None:
        cmp_proc = self._run(
            "compare",
            str(FIXTURES / "valid_run.jsonl"),
            str(FIXTURES / "candidate_compare.jsonl"),
            "--format",
            "json",
        )
        self.assertEqual(cmp_proc.returncode, 0, cmp_proc.stderr)
        diff = json.loads(cmp_proc.stdout)
        self.assertEqual(diff["milestones"]["time_to_first_ack_action_ms"]["delta_p50_ms"], -79.0)

        with tempfile.TemporaryDirectory() as tmp:
            out_jsonl = Path(tmp) / "bench.jsonl"
            bench_proc = self._run("bench", "--rounds", "1", "--output", str(out_jsonl), "--format", "json")
            self.assertEqual(bench_proc.returncode, 0, bench_proc.stderr)
            report = json.loads(bench_proc.stdout)
            self.assertEqual(report["clock_origin"], "brain.monotonic")
            self.assertGreaterEqual(report["summary"]["count"], 1)
            self.assertTrue(out_jsonl.exists())
            planner = report["by_route"]["planner:fake:directory"]
            self.assertEqual(planner["milestones"]["time_to_first_model_output_ms"]["sample_count"], 2)
            reloaded = self._run("replay", str(out_jsonl))
            self.assertEqual(reloaded.returncode, 0, reloaded.stderr)


if __name__ == "__main__":
    unittest.main()
