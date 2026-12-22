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


def criterion(index, case, scenario, half="mac", effects=None):
    """A complete verified trial for a criteria case."""
    spec = checker["CRITERIA"][case]
    names = checker["scenario_checks"](spec, half, scenario)
    expected = spec[half][scenario][0]
    if effects is None:
        effects = expected[1] if isinstance(expected, tuple) else expected
    offline = half == "offline"
    row = trial(index)
    row.update(case=case, scenario=scenario, tier="synthetic" if offline else "real_agent",
               predicates=dict.fromkeys(names, "pass"))
    row["configuration"].update(app="com.example.App", mode=min(spec["modes"]))
    if not offline:
        row["configuration"].update(distribution="local", surface="composer",
                                    modality="voice" if scenario.endswith("_spoken") else "typed")
    changes = [{"target": TARGET, "effect_id": f"{500 + i:016x}", "dispatched_ms": 20 + i, "approved": True}
               for i in range(effects)]
    row["evidence"] = {
        "class": min(checker["OFFLINE_PROOFS"] if offline else spec["proofs"]), "target": TARGET,
        "stimulus_ms": 10, "check": dict.fromkeys(names[1:], True), "counts": dict.fromkeys(spec["zero"], 0),
        "measures": dict.fromkeys(spec["measures"], 1), "effects": changes,
        "observations": [{"target": TARGET, "effect_id": change["effect_id"], "observed_ms": 200,
                          "result": "matched"} for change in changes]
        or [{"target": TARGET, "effect_id": None, "observed_ms": 200, "result": "matched"}],
    }
    if case == "W13" and scenario == "global_stop":
        row["evidence"]["measures"]["active_leases"] = 0
    return row


def every_scenario():
    return [(case, half, scenario) for case, spec in checker["CRITERIA"].items()
            for half in ("offline", "mac") for scenario in spec[half]]


def disposition(row, outcome, at, predicate, reason, *, eligibility="eligible"):
    row.update(outcome=outcome, eligibility=eligibility, failure_reason=reason)
    keys = list(row["predicates"])
    row["predicates"][at] = predicate
    for key in keys[keys.index(at) + 1:]:
        row["predicates"][key] = "unknown"
    return row


def replay(*attempts, cases=CASES):
    return checker["replay"](cases, {"schema": checker["SCHEMA"], "attempts": list(attempts)})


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

    def test_every_matrix_case_has_rules_or_a_standing_reason(self):
        matrix = checker["matrix_cases"](SCRIPT.parents[1] / "docs" / "act-guide-watch" / "MATRIX.csv")
        groups = [checker["EDIT_CASES"], checker["WATCH_CASES"], set(checker["CRITERIA"]),
                  set(checker["NOT_ATTEMPTED"])]
        self.assertEqual(len(matrix), 33)
        self.assertEqual(set(matrix), set().union(*groups))
        self.assertEqual(sum(map(len, groups)), 33)
        self.assertEqual(set(checker["NOT_ATTEMPTED"]), {"B01"})
        for name, spec in checker["CRITERIA"].items():
            self.assertTrue(spec["checks"] and (spec["offline"] or spec["mac"]), name)
            self.assertEqual(bool(spec["mac"]), bool(spec["proofs"]), name)

    def test_blocked_cases_refuse_attempts_and_keep_their_reason(self):
        for case in ("B01",):
            row = criterion(1, "W02", "second_job")
            row["case"] = case
            with self.assertRaises(ValueError):
                replay(row, cases=(case,))
            report = replay(cases=(case,))
            self.assertEqual(report["matrix"], [{"case": case, "attempts": 0}])
            entry = report["coverage"]["cases"][0]
            self.assertEqual((entry["status"], bool(entry["reason"])), ("not_attempted", True))

    def test_each_criteria_scenario_verifies_only_with_complete_evidence(self):
        for index, (case, half, scenario) in enumerate(every_scenario(), 1):
            with self.subTest(case=case, half=half, scenario=scenario):
                good = criterion(index, case, scenario, half)
                self.assertEqual(replay(good, cases=(case,))["attempts"][0]["issues"], [])

                def issues(change):
                    row = criterion(index, case, scenario, half)
                    change(row["evidence"])
                    return replay(row, cases=(case,))["attempts"][0]["issues"]

                last = checker["scenario_checks"](checker["CRITERIA"][case], half, scenario)[-1]
                for proof in ("executor_receipt", "model_verdict", "none"):
                    self.assertIn("missing_independent_proof", issues(lambda e: e.update({"class": proof})))
                self.assertIn("missing_independent_proof", issues(lambda e: e["check"].update({last: False})))
                self.assertIn("nonfresh_observation",
                              issues(lambda e: [seen.update(observed_ms=10) for seen in e["observations"]]))
                self.assertIn("nonfresh_observation", issues(lambda e: e["observations"].clear()))
                for name in good["evidence"]["counts"]:
                    self.assertIn(name, issues(lambda e: e["counts"].update({name: 1})))
                    self.assertIn("unmeasured_count", issues(lambda e: e["counts"].update({name: None})))

    def test_criteria_effects_need_approval_target_and_their_own_readback(self):
        def issues(change, case="A06", scenario="double_click"):
            row = criterion(1, case, scenario)
            change(row["evidence"])
            return set(replay(row, cases=(case,))["attempts"][0]["issues"])

        def duplicate(evidence):
            evidence["effects"].append(evidence["effects"][0].copy())

        self.assertEqual(issues(duplicate), {"duplicate_write", "unexpected_effect"})
        self.assertEqual(issues(lambda e: e["effects"][0].update(approved=False)), {"unapproved_dispatch"})
        self.assertEqual(issues(lambda e: e["effects"][0].update(target="d" * 16)), {"wrong_target"})
        self.assertEqual(issues(lambda e: e["effects"].clear()), {"missing_effect", "conflicting_observation"})
        self.assertEqual(issues(lambda e: e["observations"][0].update(result="absent")),
                         {"unobserved_effect", "conflicting_observation"})
        self.assertIn("unobserved_effect", issues(lambda e: e["observations"][0].update(effect_id=None)))
        self.assertEqual(issues(lambda e: e["observations"][0].update(result="partial"), "A03", "physical_movement"),
                         set())
        self.assertEqual(issues(lambda e: e["measures"].update(stop_ack_ms=None), "A03", "physical_movement"),
                         {"unmeasured_result"})
        self.assertEqual(issues(lambda e: e["counts"].update(late_reads=None), "W08", "revoke"), {"unmeasured_count"})
        self.assertEqual(issues(lambda e: e["measures"].update(notices=2), "W11", "decline_after_finish"),
                         {"wrong_notice_count"})
        self.assertEqual(issues(lambda e: e["measures"].update(active_leases=1), "W13", "global_stop"),
                         {"wrong_active_leases"})
        self.assertEqual(issues(lambda e: e["measures"].update(energy_mj=None), "B02", "static_recording_on"), set())
        # A refusal must have no effect.
        self.assertIn("unexpected_effect", issues(
            lambda e: e["effects"].append(criterion(2, "A06", "double_click")["evidence"]["effects"][0]),
            "A02", "decline"))
        refused = disposition(criterion(1, "A06", "double_click"), "blocked", "one_resolution", "blocked", "expired")
        self.assertIn("dispatch_on_refusal", replay(refused, cases=("A06",))["attempts"][0]["issues"])

    def test_offline_results_never_stand_in_for_the_mac_half(self):
        offline = criterion(1, "W12", "job_replaced", "offline")
        report = replay(offline, cases=("W12",))["coverage"]
        self.assertEqual(report["cases"], [{"case": "W12", "status": "partial", "missing": ["mac:job_replaced"]}])
        self.assertFalse(report["complete"])
        self.assertTrue(replay(offline, criterion(2, "W12", "job_replaced"), cases=("W12",))["coverage"]["complete"])
        # A fixture cannot claim the real tier, and offline-only cases have no Mac half.
        for changes in ({"tier": "real_agent"}, {"tier": "real_agent", "case": "W04"}):
            with self.assertRaises(ValueError):
                replay(offline | changes, cases=("W12", "W04"))
        borrowed = criterion(3, "W12", "job_replaced")
        borrowed["evidence"]["class"] = "fixture_instrumentation"
        with self.assertRaises(ValueError):
            replay(borrowed, cases=("W12",))

    def test_coverage_records_clean_failures_but_not_discrepant_rows(self):
        failed = disposition(criterion(1, "G02", "target_changed"), "failed", "fresh_scope", "failed", "not_met")
        failed["evidence"] = None
        report = replay(failed, cases=("G02",))
        self.assertTrue(report["coverage"]["complete"])
        self.assertEqual(report["criteria_results"][0]["first_attempt_verified"]["numerator"], 0)
        self.assertFalse(report["numerical_gate_met"])
        wrong_mode = criterion(2, "G02", "target_changed")
        wrong_mode["configuration"]["mode"] = "watch"
        self.assertFalse(replay(wrong_mode, cases=("G02",))["coverage"]["complete"])
        typed = criterion(3, "W05", "hindi_spoken")
        typed["configuration"]["modality"] = "typed"
        self.assertEqual(replay(typed, cases=("W05",))["attempts"][0]["issues"], ["wrong_case_configuration"])
        unchecked = criterion(4, "G02", "target_changed")
        unchecked["evidence"]["check"]["fresh_approval"] = False
        self.assertIn("predicate_without_evidence", replay(unchecked, cases=("G02",))["attempts"][0]["issues"])

    def test_original_cases_keep_their_own_vocabulary_and_gate(self):
        for watch in (False, True):
            for change in ({"surface": "mcp"}, {"mode": "guide"}, {"mode": "background"}):
                row = trial(1, watch=watch)
                row["configuration"].update(change)
                with self.assertRaises(ValueError):
                    replay(row)
        with self.assertRaises(ValueError):
            replay(disposition(trial(1), "failed", "new_document", "failed", "not_met"))
        # A discrepancy in any case blocks the numerical gate. Clean criteria rows do not feed it.
        report = replay(trial(1), criterion(2, "G02", "target_changed"), cases=(*CASES, "G02"))
        self.assertEqual([group["kind"] for group in report["cohorts"]], ["textedit"])
        self.assertFalse(report["numerical_gate_met"])

    def test_background_requires_live_proof(self):
        report = replay(criterion(1, "W11", "decline_after_finish", "offline"), cases=("W08", "W11", "W13"))
        self.assertFalse(report["coverage"]["complete"])
        self.assertEqual([case["status"] for case in report["coverage"]["cases"]], ["not_attempted"] * 3)
        for name in ("W08", "W13"):
            self.assertFalse(checker["CRITERIA"][name]["offline"])

    def test_recorded_flag_requires_every_case(self):
        with TemporaryDirectory() as temp:
            matrix, manifest = Path(temp) / "matrix.csv", Path(temp) / "manifest.json"
            matrix.write_text("ID\nG02\nB01\n", encoding="utf-8")
            cli = [sys.executable, str(SCRIPT), str(matrix)]
            self.assertEqual(subprocess.run([*cli, "--recorded"], capture_output=True, check=False).returncode, 1)
            manifest.write_text(json.dumps({"schema": checker["SCHEMA"],
                                            "attempts": [criterion(1, "G02", "target_changed")]}))
            done = subprocess.run([*cli, str(manifest), "--recorded"], capture_output=True, text=True, check=False)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)


if __name__ == "__main__":
    unittest.main()
