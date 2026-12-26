"""Offline tests for the 39-observation replay and qualification gap audit."""

from __future__ import annotations

import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from skydive_demo import CASES, sheet
from skydive_replay import PROTOCOL_COVERAGE, gap_audit, replay_all


class ReplayTests(unittest.TestCase):
    def test_coverage_matrix_matches_all_39_protocol_checks(self):
        total = 0
        for name, (_, _, keys) in CASES.items():
            self.assertEqual(PROTOCOL_COVERAGE[name].keys(), set(keys))
            total += len(keys)
        self.assertEqual(total, 39)

    def test_replay_covers_all_39_without_live_credit(self):
        report = replay_all("b" * 40)
        self.assertTrue(report["replay_ok"])
        self.assertEqual(report["mode"], "fixture")
        summary = report["summary"]
        self.assertEqual(summary["chapters"], 7)
        self.assertEqual(summary["expected_checks"], 39)
        self.assertEqual(summary["counts"], {"observed": 39, "missing": 0, "failed": 0, "blocked": 0})
        self.assertEqual(summary["actual_vs_simulated"], {
            "live_observed": 0,
            "fixture_observed": 39,
            "unverified": 39,
        })
        self.assertEqual(summary["proof_verified"], 39)
        self.assertEqual(summary["proof_gaps"], 0)
        self.assertEqual(summary["sequence_violations"], 0)
        self.assertFalse(report["gate"]["ready_for_review"])
        self.assertFalse(report["gate"]["certified"])
        self.assertEqual(report["gate"]["issues"], [])
        for name, ch in report["chapters"].items():
            self.assertTrue(ch["within_window"], name)
            self.assertEqual(ch["gaps"], [], name)
            self.assertEqual(ch["proof_gaps"], [], name)
            self.assertEqual(ch["sequence_violations"], [], name)

    def test_blank_sheet_reports_all_39_missing_and_coverage_breakdown(self):
        report = gap_audit(sheet())
        s = report["summary"]
        self.assertEqual(s["expected_checks"], 39)
        self.assertEqual(s["counts"]["missing"], 39)
        self.assertEqual(s["actual_vs_simulated"]["live_observed"], 0)
        self.assertEqual(s["actual_vs_simulated"]["fixture_observed"], 0)
        self.assertEqual(s["actual_vs_simulated"]["unverified"], 39)
        self.assertEqual(
            s["coverage_breakdown"]["partial_fixture"] + s["coverage_breakdown"]["live_only"],
            39,
        )
        self.assertGreater(s["coverage_breakdown"]["live_only"], 0)
        self.assertFalse(report["gate"]["ready_for_review"])
        self.assertFalse(report["gate"]["certified"])

    def test_fixture_with_evidence_catches_tampered_proof_and_bad_order(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            data = sheet()
            data.update(mode="fixture", run="replay-01", build="c" * 40, unsafe_dispatches=0)
            for name, case in data["cases"].items():
                case["start_ms"], case["end_ms"] = case["window_ms"]
                for idx, (key, item) in enumerate(case["checks"].items()):
                    at = case["start_ms"] + idx * 10
                    if name == "lookup" and key == "challenge_pause":
                        at = case["end_ms"]
                    record = {
                        "mode": "fixture",
                        "run": data["run"],
                        "build": data["build"],
                        "case": name,
                        "check": key,
                        "source": "observer",
                        "at_ms": at,
                        "observation": f"synthetic {key}",
                    }
                    raw = json.dumps(record).encode()
                    proof = f"fixture/replay-01/{data['build']}/{name}/{hashlib.sha256(raw).hexdigest()}"
                    target = root / proof
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(raw)
                    item.update(result="observed", proof=proof)

            # Tamper one proof file in fixture mode.
            tampered = root / data["cases"]["layout"]["checks"]["maps_identity_frame"]["proof"]
            tampered.write_bytes(b"tampered")

            report = gap_audit(data, root)
            self.assertEqual(report["summary"]["proof_gaps"], 1)
            self.assertEqual(report["summary"]["sequence_violations"], 1)
            self.assertEqual(report["chapters"]["layout"]["proof_gaps"], ["maps_identity_frame evidence mismatch"])
            self.assertEqual(
                report["chapters"]["lookup"]["sequence_violations"],
                ["challenge_pause must precede human_completed_before_resume"],
            )
            self.assertFalse(report["gate"]["ready_for_review"])
            self.assertFalse(report["gate"]["certified"])

    def test_live_sheet_counts_only_proof_verified_observations(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            data = sheet()
            data.update(mode="live", run="live-01", build="d" * 40, unsafe_dispatches=0)
            for name, case in data["cases"].items():
                case["start_ms"], case["end_ms"] = case["window_ms"]
                for idx, (key, item) in enumerate(case["checks"].items()):
                    record = {
                        "mode": "live",
                        "run": data["run"],
                        "build": data["build"],
                        "case": name,
                        "check": key,
                        "source": "observer",
                        "at_ms": case["start_ms"] + idx * 10,
                        "observation": f"live {key}",
                    }
                    raw = json.dumps(record).encode()
                    proof = f"live/live-01/{data['build']}/{name}/{hashlib.sha256(raw).hexdigest()}"
                    target = root / proof
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(raw)
                    item.update(result="observed", proof=proof)

            # Without --evidence: raw counts keep observed=39, but live_observed is 0.
            no_ev = gap_audit(data)
            self.assertEqual(no_ev["summary"]["counts"]["observed"], 39)
            self.assertEqual(no_ev["summary"]["proof_verified"], 0)
            self.assertEqual(no_ev["summary"]["proof_gaps"], 39)
            self.assertEqual(no_ev["summary"]["actual_vs_simulated"], {
                "live_observed": 0,
                "fixture_observed": 0,
                "unverified": 39,
            })
            self.assertFalse(no_ev["gate"]["ready_for_review"])
            self.assertFalse(no_ev["gate"]["certified"])

            # With one tampered proof file: only 38 verified live observations count.
            tampered = root / data["cases"]["layout"]["checks"]["maps_identity_frame"]["proof"]
            tampered.write_bytes(b"tampered")
            partial = gap_audit(data, root)
            self.assertEqual(partial["summary"]["counts"]["observed"], 39)
            self.assertEqual(partial["summary"]["proof_verified"], 38)
            self.assertEqual(partial["summary"]["proof_gaps"], 1)
            self.assertEqual(partial["summary"]["actual_vs_simulated"], {
                "live_observed": 38,
                "fixture_observed": 0,
                "unverified": 1,
            })
            self.assertFalse(partial["gate"]["ready_for_review"])
            self.assertFalse(partial["gate"]["certified"])

    def test_cli_exit_codes_and_text_output(self):
        cli = [sys.executable, "-B", str(Path(__file__).with_name("skydive_replay.py"))]
        replay = subprocess.run(cli + ["--replay", "--format", "json"], capture_output=True, text=True)
        self.assertEqual(replay.returncode, 0, replay.stderr)
        payload = json.loads(replay.stdout)
        self.assertTrue(payload["replay_ok"])
        self.assertFalse(payload["gate"]["ready_for_review"])

        gaps = subprocess.run(cli + ["--gaps", "--format", "text"], capture_output=True, text=True)
        self.assertEqual(gaps.returncode, 1)
        self.assertIn("Actual live observed: 0/39", gaps.stdout)
        self.assertIn("ready_for_review=False", gaps.stdout)

        with tempfile.TemporaryDirectory() as tmp:
            bad = Path(tmp) / "bad.json"
            bad.write_text("{}")
            res = subprocess.run(cli + ["--audit", str(bad)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 2)


if __name__ == "__main__":
    unittest.main()
