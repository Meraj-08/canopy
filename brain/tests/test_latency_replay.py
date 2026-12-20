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

    def test_secrets_are_redacted_in_output(self) -> None:
        raw = "Authorization: Bearer abcdef1234567890 key=sk-proj-secretvalue1234567890 OPENAI_API_KEY=mysecret99"
        cleaned = redact_text(raw)
        self.assertNotIn("abcdef1234567890", cleaned)
        self.assertNotIn("sk-proj-secretvalue1234567890", cleaned)
        self.assertNotIn("mysecret99", cleaned)
        self.assertIn("[REDACTED]", cleaned)

        rec = TelemetryRecorder.load_path(FIXTURES / "valid_run.jsonl", strict=True)
        table = rec.format_latency_report(strict_clocks=True, redact_secrets=True)
        self.assertNotIn("sk-proj-secretvalue1234567890", table)
        self.assertIn("[REDACTED]", table)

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
            reloaded = self._run("replay", str(out_jsonl))
            self.assertEqual(reloaded.returncode, 0, reloaded.stderr)


if __name__ == "__main__":
    unittest.main()
