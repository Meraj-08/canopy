import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from performance_report import FIELDS, usage_report

ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "brain/tests/fixtures/latency"


class PerformanceReportTests(unittest.TestCase):
    def setUp(self):
        self.call = dict(call_id="c", model="private-model", usage=dict(zip(FIELDS, [100, 20, 10, 5])))
        self.rates = {"private-model": dict(zip(FIELDS, [2, 1, 4, 8]))}

    def summarize(self, attempts):
        usage = dict(source="fixture", basis="provider_reported", attempts=attempts)
        return usage_report(["a", "b"], "fixture", usage, self.rates)

    def test_cache_and_explicit_no_calls(self):
        result = self.summarize({"a": [self.call], "b": []})
        self.assertEqual(result["total_tokens"], 135)
        self.assertEqual(result["estimated_total_usd"], "0.0003")
        self.assertEqual(self.summarize({"a": [], "b": []})["total_tokens"], 0)

    def test_partial_and_unpriced(self):
        for attempts in ({"a": [self.call]}, {"a": [self.call], "b": [dict(call_id="d", usage=None)]}):
            result = self.summarize(attempts)
            self.assertEqual(result["missing_attempts"], 1)
            self.assertEqual(result["priced_subtotal_usd"], "0.0003")
            self.assertIsNone(result["estimated_total_usd"])
            self.assertIsNone(result["total_tokens"])
        del self.rates["private-model"][FIELDS[1]]
        result = self.summarize({"a": [self.call], "b": []})
        self.assertIsNone(result["estimated_total_usd"])
        self.assertEqual(result["total_tokens"], 135)

    def test_invalid_accounting(self):
        for attempts in ({"x": []}, {"a": [self.call], "b": [self.call]}):
            with self.assertRaises(ValueError):
                self.summarize(attempts)
        for bad in (True, -1, 1.2):
            self.call["usage"][FIELDS[0]] = bad
            with self.assertRaises(ValueError):
                self.summarize({"a": [self.call]})
        self.rates["private-model"][FIELDS[0]] = -1
        with self.assertRaises(ValueError):
            self.summarize({})

    def cli(self, source, path, *args, status=0):
        result = subprocess.run([sys.executable, "-B", ROOT / "scripts/performance_report.py",
                                 "--source", source, path, *args], capture_output=True, text=True)
        self.assertEqual(result.returncode, status, result.stderr)
        self.assertNotIn("private", result.stdout + result.stderr)
        if not status:
            return json.loads(result.stdout)

    def test_paired_harness_errors_excluded_from_measurements(self):
        error = dict(product="Canopy", outcome="harness_error", verified=False,
                     task="failed", round=1, problems=["private"])
        runs = [error, dict(error, product="Freefall")]
        data = dict(schema="canopy.paired_real_apps.v1", evidence_tier="real_apps_scripted_planner",
                    measured=dict(runs=runs))
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "paired.json"
            path.write_text(json.dumps(data))
            empty = self.cli("paired", path)
            self.assertEqual((empty["attempts"], empty["harness_errors"]), (0, 1))
            self.assertIsNone(empty["usage"]["total_tokens"])
            self.assertIsNone(empty["usage"]["estimated_total_usd"])
            self.assertIsNone(empty["latency"]["verified"]["p50_ms"])

            runs.append(dict(product="Canopy", outcome="verified", verified=True,
                             task="completed", round=1, seconds=dict(verified=0.25)))
            path.write_text(json.dumps(data))
            result = self.cli("paired", path)
            self.assertEqual((result["attempts"], result["verified"], result["harness_errors"]), (1, 1, 1))
            self.assertEqual(result["usage"]["missing_attempts"], 1)
            self.assertEqual(result["latency"]["verified"],
                             dict(sample_count=1, missing_count=0, p50_ms=250, p95_ms=250))

    def test_existing_evidence(self):
        fixture = self.cli("fixture", FIXTURES / "valid_run.jsonl")
        self.assertEqual(fixture["passed_steps"], 3)
        self.assertEqual(fixture["latency"]["time_to_first_ack_action_ms"]["missing_count"], 1)
        self.cli("fixture", FIXTURES / "mixed_clocks.jsonl", status=2)
        paired = self.cli("paired", ROOT / "benchmarks/whole_tasks/results/paired-2026-12-26-canopy-62b7a4a2.json")
        self.assertEqual(paired["source"], "real_apps_scripted_planner")
        self.assertEqual(paired["attempts"], 44)
        self.assertEqual(paired["latency"]["verified"]["p50_ms"], 508)
        self.assertIsNone(paired["usage"]["observed_tokens"])
        self.assertIsNone(paired["usage"]["estimated_total_usd"])

    def test_private_fields_and_mismatched_source(self):
        with tempfile.TemporaryDirectory() as directory:
            trace, usage, rates = [Path(directory) / name for name in ("private", "usage", "rates")]
            sample = json.loads((FIXTURES / "valid_run.jsonl").read_text().splitlines()[0])
            sample.update(command="private", route="private", provider="private", attempt_id="private")
            trace.write_text(json.dumps(sample))
            usage.write_text(json.dumps(dict(source="fixture", basis="provider_reported",
                                             trace_sha256=hashlib.sha256(trace.read_bytes()).hexdigest(),
                                             attempts={"private": [self.call]})))
            rates.write_text(json.dumps(self.rates))
            args = (trace, "--usage", usage, "--rates", rates)
            self.assertEqual(self.cli("fixture", *args)["usage"]["estimated_total_usd"], "0.0003")
            self.cli("real", *args, status=2)
            trace.write_text(trace.read_text() + "\n")
            self.cli("fixture", *args, status=2)
            usage.write_text('{"private":1,"private":2}')
            self.cli("fixture", *args, status=2)
