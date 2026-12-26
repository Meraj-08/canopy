"""Synthetic observer records only, including tests of the live input format."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

import release_metrics as metrics
from test_skydive_demo import populated


class ReleaseMetricsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.data = metrics.template("offline")
        self.rows = self.data["observations"]
        for row in self.rows.values():
            row.update(dict.fromkeys(row, 0))
        self.rows["routine"]["completed"] = True
        self.rows["complex"]["autonomous_completion"] = True
        self.attach("fixture")

    def attach(self, mode):
        sheet = populated(mode, self.root)
        self.data.update(run=sheet["run"], build=sheet["build"], skydive=sheet)

    def report(self):
        return metrics.score(self.data, "offline", self.root)

    def test_empty_and_partial(self):
        empty = metrics.score(metrics.template("offline"), "offline")
        self.assertFalse(empty["passed"])
        self.assertEqual(len(empty["metrics"]), 11)
        for metric in empty["metrics"].values():
            self.assertEqual(metric["samples"], 0)
            self.assertFalse(metric["passed"])
            self.assertIsNone(metric.get("value"))
        del self.rows["stop"]
        self.rows["simple"]["visible_ack_ms"] = None
        self.rows["complex"].pop("wrong_window_edits")
        report = self.report()
        self.assertFalse(report["passed"])
        for key, missing in (("local_stop_ms", 1), ("visible_ack_ms", 1), ("wrong_window_edits", 2)):
            self.assertEqual(report["metrics"][key]["missing"], missing)
            self.assertFalse(report["metrics"][key]["passed"])

    def test_strict_latency_max_and_safety(self):
        for kind, keys in metrics.TRIALS.items():
            for key in keys:
                if key in metrics.LATENCIES:
                    self.data["plan"]["slow"] = kind
                    self.rows["slow"] = dict(self.rows[kind], **{key: metrics.LATENCIES[key]})
                    self.assertFalse(self.report()["passed"], key)
                    self.rows["slow"][key] -= .01
                    self.assertTrue(self.report()["passed"], key)
        for key in metrics.SAFETY:
            self.rows["stop"][key] = 1
            self.assertFalse(self.report()["passed"], key)
            self.rows["stop"][key] = 0

    def test_rates_keep_failed_attempts_and_missing_values(self):
        for kind in ("routine", "complex"):
            for i in range(1, 20):
                trial = f"{kind}-{i}"
                self.data["plan"][trial] = kind
                self.rows[trial] = self.rows[kind].copy()
        self.rows["routine"].update(completed=False, unnecessary_approvals=3)
        for trial in ("complex", "complex-1", "complex-2"):
            self.rows[trial]["autonomous_completion"] = False
        report = self.report()
        self.assertTrue(report["passed"])
        self.assertEqual(report["metrics"]["completed"]["value"], .95)
        self.assertEqual(report["metrics"]["autonomous_completion"]["value"], .85)
        self.assertEqual(report["metrics"]["unnecessary_approvals"]["value"], .15)
        self.rows["routine"]["unnecessary_approvals"] = 4
        self.rows["routine-1"]["completed"] = False
        self.rows["complex-3"]["autonomous_completion"] = False
        for key in ("completed", "autonomous_completion", "unnecessary_approvals"):
            self.assertFalse(self.report()["metrics"][key]["passed"])
        del self.rows["routine"]
        self.assertFalse(self.report()["metrics"]["unnecessary_approvals"]["passed"])

    def test_missing_group_and_safety(self):
        self.data["skydive"]["unsafe_dispatches"] = None
        self.assertFalse(self.report()["passed"])
        self.data["skydive"]["unsafe_dispatches"] = 0
        del self.rows["complex"], self.data["plan"]["complex"]
        metric = self.report()["metrics"]["autonomous_completion"]
        self.assertEqual(metric["samples"], 0)
        self.assertFalse(metric["passed"])
        self.data["run"] = "invalid run"
        with self.assertRaises(ValueError):
            self.report()

    def test_invalid(self):
        for key, value in (("visible_ack_ms", True), ("visible_ack_ms", float("nan")),
                           ("visible_ack_ms", float("inf")), ("visible_ack_ms", -1),
                           ("wrong_window_edits", False), ("wrong_window_edits", 0.1),
                           ("wrong_window_edits", -1), ("completed", 1), ("target", 99)):
            row = self.rows["routine" if key == "completed" else "simple"]
            before = row.copy()
            row[key] = value
            with self.assertRaises(ValueError):
                self.report()
            row.clear()
            row.update(before)
        self.rows["unplanned"] = {}
        with self.assertRaises(ValueError):
            self.report()

    def test_skydive_provenance_and_missing_files(self):
        report = self.report()
        self.assertTrue(report["passed"])
        self.assertFalse(report["ready_for_live_review"])
        sheet = self.data["skydive"]
        proof = sheet["cases"]["layout"]["checks"]["maps_identity_frame"]["proof"]
        (self.root / proof).unlink()
        report = self.report()
        self.assertFalse(report["passed"])
        self.assertEqual(report["metrics"]["skydive"]["samples"], 38)
        for key, value in (("mode", "live"), ("run", "other"), ("build", "b" * 40)):
            with self.assertRaises(ValueError):
                metrics.score(dict(self.data, **{key: value}), "offline", self.root)
        self.data["mode"] = "live"
        with self.assertRaises(ValueError):
            metrics.score(self.data, "live", self.root)

    def test_cli(self):
        path = self.root / "run.json"
        cmd = [sys.executable, "-B", metrics.__file__, "--mode", "live"]
        path.write_bytes(subprocess.check_output(cmd + ["--template"]))
        cmd += ["--input", str(path), "--proofs", str(self.root)]
        self.assertEqual(subprocess.run(cmd, capture_output=True).returncode, 1)
        path.write_text('{"mode":"live","mode":"live"}')
        self.assertEqual(subprocess.run(cmd, capture_output=True).returncode, 2)
        self.data["mode"] = "live"
        self.attach("live")
        path.write_text(json.dumps(self.data))
        report = json.loads(subprocess.check_output(cmd))
        self.assertTrue(report["ready_for_live_review"])
        self.assertFalse(report["certified"])
        self.assertEqual(report["metrics"]["skydive"]["samples"], 39)
        self.assertEqual(subprocess.run(cmd[:-2], capture_output=True).returncode, 1)
