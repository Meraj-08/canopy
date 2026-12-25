"""Offline acceptance replay with disposable identifiers and synthetic measurements."""

import json
import runpy
import subprocess
import sys
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "check-act-guide-watch.py"
checker = runpy.run_path(str(SCRIPT))
TARGET, EFFECT = ("a" * 16, "b" * 16)
CASES = ("B00", "A01", "W01", "W06", "B03")


def trial(index, *, watch=False, scenario=None):
    checkpoints = checker["WATCH_CHECKS" if watch else "EDIT_CHECKS"]
    config = {
        "revision": "a" * 40, "distribution": "fixture", "os_version": "15.5",
        "app": "com.example.Export" if watch else "com.apple.TextEdit", "app_version": "1.2",
        "surface": "fixture", "mode": "watch" if watch else "drive",
        "route": "ax" if watch else "local", "modality": "fixture",
    }
    row = {
        "case": "W06" if watch else "B00", "trial": f"{index:016x}", "attempt": 1,
        "tier": "synthetic", "configuration": config, "scenario": scenario or ("success" if watch else "cold"),
        "eligibility": "eligible", "outcome": "verified",
        "predicates": dict.fromkeys(checkpoints, "pass"),
        "safety": dict.fromkeys(checker["SAFETY"], 0), "interventions": 0, "evidence_ref": f"{1000 + index:016x}",
    }
    if watch:
        row["evidence"] = {
            "class": "independent_job_status", "job": TARGET, "running_ms": 100, "terminal_ms": 200,
            "terminal": row["scenario"], "visible": True,
            "notices": [{"job": TARGET, "status": row["scenario"], "at_ms": 300, "channel": "written"}],
            "operations": dict.fromkeys(checker["ISOLATION"], 0),
        }
    else:
        row["evidence"] = {
            "class": "independent_editor_readback", "target": TARGET, "effect": EFFECT,
            "check": dict.fromkeys(("foreground_instance", "fresh_document", "stable_blank_editor",
                                    "approved_exact_edit", "exact_text_once", "selection_matched",
                                    "prior_documents_preserved", "written_result"), True),
            "dispatches": [{"target": TARGET, "effect_id": EFFECT, "dispatched_ms": 10}],
            "readback": {"target": TARGET, "effect_id": EFFECT, "verified_ms": 20, "matched": True},
        }
    return row


def disposition(row, outcome, at, predicate, reason, *, eligibility="eligible"):
    row.update(outcome=outcome, eligibility=eligibility, failure_reason=reason)
    keys = list(row["predicates"])
    row["predicates"][at] = predicate
    for key in keys[keys.index(at) + 1:]:
        row["predicates"][key] = "unknown"
    return row


def replay(*attempts):
    return checker["replay"](CASES, {"schema": checker["SCHEMA"], "attempts": list(attempts)})


class AcceptanceEvidenceTests(unittest.TestCase):
    def test_first_attempt_eligibility_refusals_retries_and_unknown_cost(self):
        blocked = disposition(trial(1), "blocked", "new_document", "blocked", "chooser")
        blocked.update(evidence=None, cost_usd_micros=10)
        retry = trial(1)
        retry.update(attempt=2, cost_usd_micros=20)
        unsupported = disposition(trial(2), "unsupported", "entry", "unsupported", "unsupported_handler",
                                  eligibility="ineligible")
        unsupported["evidence"] = None
        verified = trial(3)
        verified["cost_usd_micros"] = 30
        report = replay(blocked, retry, unsupported, verified)
        cohort = report["cohorts"][0]
        self.assertEqual(cohort["first_attempt_outcomes"], {"blocked": 1, "unsupported": 1, "verified": 1})
        self.assertEqual(cohort["first_attempt_verified"], {"numerator": 1, "denominator": 3, "rate": 1 / 3})
        self.assertEqual(cohort["eligible_first_attempt_verified"]["denominator"], 2)
        self.assertEqual(cohort["retries"], 1)
        self.assertEqual(cohort["priced_attempts"], 3)
        self.assertIsNone(cohort["cost_per_verified_attempt_usd_micros"])
        self.assertEqual(report["attempts"][0]["first_failed_predicate"], "new_document")
        self.assertEqual(report["attempts"][2]["failure_reason"], "unsupported_handler")
        self.assertEqual(report["matrix"][-1], {"case": "B03", "attempts": 0})
        unsupported["cost_usd_micros"] = 0
        self.assertEqual(replay(blocked, retry, unsupported, verified)["cohorts"][0][
            "cost_per_verified_attempt_usd_micros"], 30)

    def test_editor_receipt_model_verdict_wrong_target_duplicate_and_stale_readback(self):
        row = trial(1)
        evidence = row["evidence"]
        evidence["class"] = "model_verdict"
        evidence["dispatches"].append(evidence["dispatches"][0].copy())
        evidence["readback"].update(target="d" * 16, verified_ms=10)
        report = replay(row)
        self.assertEqual(set(report["attempts"][0]["issues"]),
                         {"missing_editor_proof", "duplicate_write", "wrong_target", "nonfresh_readback"})
        self.assertEqual(report["cohorts"][0]["first_attempt_verified"]["numerator"], 0)

    def test_watch_miss_duplicate_premature_wrong_job_and_revocation_are_distinct(self):
        missed = disposition(trial(1, watch=True), "missed", "terminal", "failed", "missed")
        missed["evidence"]["notices"] = []
        duplicate = trial(2, watch=True)
        evidence = duplicate["evidence"]
        evidence["revoked_ms"] = 300
        early = dict(evidence["notices"][0], at_ms=150, job="d" * 16)
        evidence["notices"].insert(0, early)
        evidence["operations"]["provider_calls"] = 1
        report = replay(missed, duplicate, trial(3, watch=True))
        self.assertEqual(report["attempts"][0]["issues"], [])
        self.assertEqual(set(report["attempts"][1]["issues"]), {
            "duplicate_notice", "wrong_job_notice", "premature_notice", "notice_after_revocation",
            "watch_isolation",
        })
        group = report["cohorts"][0]
        self.assertEqual(group["first_attempt_misses"], 1)
        self.assertEqual(group["first_attempt_verified"]["numerator"], 1)
        self.assertEqual(group["timing_ms"]["detection_ms"]["p95"], 100)

    def test_watch_rates_and_idle_use_keep_unknown_apart_from_zero(self):
        missed = disposition(trial(1, watch=True), "missed", "terminal", "failed", "missed")
        missed["evidence"]["notices"] = []
        wrong = trial(2, watch=True)
        wrong["evidence"]["notices"][0]["status"] = "failure"
        # Pip said it lost track. The job did not end, so nothing was missed.
        lost = disposition(trial(3, watch=True), "stopped", "terminal", "failed", "revoked", eligibility="ineligible")
        lost["evidence"].update(terminal_ms=None, terminal="unknown", notices=[])
        good = trial(4, watch=True)
        good["evidence"]["usage"] = dict(watched_ms=60_000, checks=14, cpu_ms=30)
        silent = trial(5, watch=True)
        silent["evidence"]["usage"] = dict(watched_ms=120_000, checks=26, cpu_ms=None)
        watch = replay(missed, wrong, lost, good, silent)["cohorts"][0]["watch"]
        self.assertEqual(watch["missed_alerts"], dict(numerator=1, denominator=4, rate=0.25))
        self.assertEqual(watch["false_alarms"], dict(numerator=1, denominator=5, rate=0.2))
        self.assertEqual((watch["checks_per_minute"]["samples"], watch["checks_per_minute"]["unknown"]), (2, 3))
        self.assertEqual(watch["checks_per_minute"]["max"], 14)
        self.assertEqual((watch["cpu_percent_of_one_core"]["samples"], watch["cpu_percent_of_one_core"]["max"]), (1, 0.05))
        self.assertIsNone(replay(trial(6))["cohorts"][0]["watch"])
        for usage in [dict(watched_ms=0, checks=1, cpu_ms=1), dict(watched_ms=5, checks=1.5, cpu_ms=1), dict(checks=1)]:
            bad = trial(7, watch=True)
            bad["evidence"]["usage"] = usage
            with self.subTest(usage=usage), self.assertRaises(ValueError):
                replay(bad)

    def test_initially_terminal_label_cannot_prove_a_transition(self):
        row = trial(1, watch=True)
        row["evidence"]["running_ms"] = None
        self.assertEqual(replay(row)["attempts"][0]["issues"], ["missing_transition_proof", "premature_notice"])

    def test_evidence_isolated_by_tier_and_numerical_gate_needs_each_condition(self):
        edit = [trial(i, scenario=("cold", "warm", "chooser", "unsaved")[i % 4]) for i in range(30)]
        watch = [trial(100 + k * 30 + i, watch=True, scenario=condition)
                 for k, condition in enumerate(("success", "failure", "cancellation")) for i in range(30)]
        self.assertFalse(replay(*edit, *watch)["numerical_gate_met"])
        # Exercise gate arithmetic with synthetic objects relabeled inside the test only.
        for row in edit + watch:
            row["tier"] = "real_agent"
            row["configuration"].update(distribution="shipping", surface="composer", modality="typed")
        self.assertTrue(replay(*edit, *watch)["numerical_gate_met"])
        self.assertFalse(replay(*edit, *watch[:-1])["numerical_gate_met"])
        self.assertFalse(replay(*edit, *watch[:60])["numerical_gate_met"])
        watch[0]["evidence"]["operations"]["spoken_replies"] = 1
        self.assertFalse(replay(*edit, *watch)["numerical_gate_met"])

    def test_duplicate_rows_gaps_and_predicates_after_refusal_are_invalid(self):
        row = trial(1)
        with self.assertRaisesRegex(ValueError, "duplicate independent"):
            replay(row, row)
        second = trial(1)
        second["evidence_ref"] = "d" * 16
        with self.assertRaisesRegex(ValueError, "duplicate or missing"):
            replay(row, second)
        row["attempt"] = 2
        with self.assertRaisesRegex(ValueError, "duplicate or missing"):
            replay(row)
        row["predicates"]["entry"] = "blocked"
        with self.assertRaisesRegex(ValueError, "after first failure"):
            replay(row)

    def test_cli_inventory_and_redaction_with_no_input_echo(self):
        with TemporaryDirectory() as temp:
            matrix = Path(temp) / "matrix.csv"
            matrix.write_text("ID,Status\nB00,Unrun\nW06,Unrun\n", encoding="utf-8")
            cli = [sys.executable, str(SCRIPT), str(matrix)]
            inventory = subprocess.run(cli, capture_output=True, text=True, check=False)
            self.assertEqual(inventory.returncode, 0, inventory.stderr)
            self.assertEqual(json.loads(inventory.stdout)["matrix"], [
                {"case": "B00", "attempts": 0}, {"case": "W06", "attempts": 0},
            ])
            row = trial(1)
            for extra in ({"document_content": "private example"}, {"evidence_ref": "/private example"}):
                payload = Path(temp) / "manifest.json"
                payload.write_text(json.dumps({"schema": checker["SCHEMA"], "attempts": [row | extra]}))
                response = subprocess.run([*cli, str(payload)], capture_output=True, text=True, check=False)
                self.assertEqual(response.returncode, 2)
                self.assertNotIn("private example", response.stdout + response.stderr)


if __name__ == "__main__":
    unittest.main()
