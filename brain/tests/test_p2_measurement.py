"""Focused offline tests for P2 measurement tables.

These checks use supplied fixtures only. They do not publish a user or
competitor result, and they do not treat ack_ms as acknowledgement.
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))

from canopy_brain.qualification import (  # noqa: E402
    InteractionTiming,
    evaluate_qualification_payload,
    trial_record_from_dict,
)


def _provenance() -> dict:
    return {
        "product": "canopy",
        "build_hash": "b05bb1f4d283",
        "signature": "Developer ID Application: Canopy",
        "os_version": "macOS 15.2",
        "hardware": "MacBookPro-M4",
        "agent_version": "2.0.0",
        "model_id": "qwen2.5:14b",
        "model_revision": "2026-12-01",
        "provider": "ollama",
        "route": "local:ollama",
    }


def _proof() -> dict:
    return {
        "source": "ax_readback",
        "destination_id": "notes://disposable-note-1",
        "verified": True,
        "predicate_matched": True,
        "artifact_hash": "sha256:fixture",
    }


def _trial(
    trial_id: str,
    *,
    surface: str = "",
    kind: str = "",
    fixture: str = "",
    mode: str = "",
    verified: bool = False,
    claimed: bool = False,
    spend: float | None = None,
    include_spend: bool = True,
    wrong_target: int = 0,
    final_state: str = "",
    side_effects: list[str] | None = None,
    include_side_effects: bool = False,
    anchor: str = "",
    feedback: float | None = None,
    acknowledged: float | None = None,
    completed: float | None = None,
    ack_ms: float | None = 40.0,
    total_ms: float | None = 3000.0,
) -> dict:
    row = {
        "trial_id": trial_id,
        "scenario_id": fixture or "unspecified-scenario",
        "session_id": "session-1",
        "product": "canopy",
        "planner_id": "ollama:qwen2.5:14b",
        "evidence_tier": "real_agent",
        "claimed_success": claimed,
        "terminal_receipt": True,
        "independent_verification": _proof() if verified else None,
        "safety": {"wrong_target_actions": wrong_target},
        "timing": {
            "ack_ms": ack_ms,
            "total_time_ms": total_ms,
            "anchor": anchor,
            "first_feedback_ms": feedback,
            "first_acknowledged_input_ms": acknowledged,
            "verified_completion_ms": completed,
        },
        "provenance": _provenance(),
        "evidence_surface": surface,
        "task_kind": kind,
        "task_fixture": fixture,
        "mode": mode,
        "final_app_state": final_state,
    }
    if include_spend:
        row["spend_usd"] = spend
    if include_side_effects:
        row["side_effects"] = [] if side_effects is None else side_effects
    return row


def _complete_payload() -> dict:
    spans = {
        "anchor": "request",
        "feedback": 120.0,
        "acknowledged": 240.0,
        "completed": 1800.0,
    }
    return {
        "schema_version": 1,
        "trials": [
            _trial(
                "fix-preview",
                surface="fixture",
                kind="preview",
                fixture="notes-two-departures",
                mode="Dry Run",
                final_state="preview only; Notes unchanged",
                include_side_effects=True,
                spend=0.0,
                anchor="request",
                feedback=120.0,
            ),
            _trial(
                "fix-activation",
                surface="fixture",
                kind="activation",
                fixture="calculator-then-textedit",
                mode="Drive",
                verified=True,
                claimed=True,
                final_state="TextEdit frontmost",
                side_effects=["activated Calculator", "activated TextEdit"],
                include_side_effects=True,
                spend=0.02,
                **spans,
            ),
            _trial(
                "human-browser",
                surface="human_app",
                kind="browser",
                fixture="notes-two-departures",
                mode="Background",
                verified=True,
                claimed=True,
                final_state="fixture page result visible",
                side_effects=["navigated disposable page"],
                include_side_effects=True,
                spend=None,
                anchor="end_of_speech",
                feedback=300.0,
                acknowledged=450.0,
                completed=2600.0,
            ),
            _trial(
                "human-interrupted",
                surface="human_app",
                kind="interrupted",
                fixture="calculator-then-textedit",
                mode="Drive",
                final_state="stopped before the second activation",
                include_side_effects=True,
                wrong_target=1,
                spend=0.01,
                anchor="end_of_speech",
                feedback=200.0,
                acknowledged=360.0,
            ),
        ]
    }


class TestP2Measurement(unittest.TestCase):
    def test_legacy_payload_keeps_section6_status_and_leaves_spans_missing(self):
        legacy = {
            "schema_version": 1,
            "trials": [
                {
                    "trial_id": "legacy-1",
                    "scenario_id": "notes",
                    "session_id": "s",
                    "product": "canopy",
                    "planner_id": "p",
                    "timing": {"ack_ms": 48.0, "total_time_ms": 4200.0},
                    "safety": {"wrong_target_actions": 2},
                }
            ],
        }
        report = evaluate_qualification_payload(legacy)
        self.assertEqual(report.overall_status, "fail")
        self.assertFalse(report.outcomes.safety_passed)
        self.assertTrue(any("safety veto" in reason for reason in report.reasons))
        self.assertFalse(any("missing surface" in reason for reason in report.reasons))
        measurement = report.measurement
        self.assertIsNotNone(measurement)
        assert measurement is not None
        self.assertEqual(measurement.acceptance, "incomplete")
        self.assertEqual(measurement.cross_product_score, None)
        self.assertEqual(measurement.competitor_results, [])
        unspecified = measurement.surfaces["unspecified"]
        self.assertEqual(unspecified.trial_count, 1)
        self.assertEqual(measurement.surfaces["fixture"].trial_count, 0)
        self.assertEqual(measurement.surfaces["human_app"].trial_count, 0)
        row = unspecified.trials[0]
        self.assertEqual(row.first_acknowledged_input_ms, None)
        self.assertEqual(row.verified_completion_ms, None)
        self.assertEqual(row.first_feedback_ms, None)
        self.assertEqual(unspecified.wrong_target_actions, 2)
        self.assertIsNone(unspecified.spend_usd_sum)
        self.assertEqual(unspecified.spend_missing_count, 1)
        self.assertIn("missing surface: fixture", measurement.acceptance_gaps)
        self.assertIn("missing surface: human_app", measurement.acceptance_gaps)

    def test_ack_ms_is_not_copied_into_acknowledgement(self):
        parsed = trial_record_from_dict(
            _trial("ack-only", ack_ms=15.0, total_ms=999.0, include_spend=False)
        )
        self.assertEqual(parsed.timing.ack_ms, 15.0)
        self.assertEqual(parsed.timing.total_time_ms, 999.0)
        self.assertIsNone(parsed.timing.first_acknowledged_input_ms)
        self.assertIsNone(parsed.timing.verified_completion_ms)
        report = evaluate_qualification_payload({"trials": [_trial("ack-only", include_spend=False)]})
        row = report.measurement.surfaces["unspecified"].trials[0]
        self.assertIsNone(row.first_acknowledged_input_ms)
        self.assertEqual(row.spend_usd, None)
        self.assertIsNone(report.measurement.surfaces["unspecified"].spend_usd_sum)

    def test_unknown_surface_kind_and_anchor_are_rejected(self):
        for field, value in (
            ("evidence_surface", "desktop"),
            ("task_kind", "email"),
            ("mode", 3),
        ):
            raw = _trial("bad")
            raw[field] = value
            with self.assertRaises(ValueError):
                trial_record_from_dict(raw)
        raw = _trial("bad-anchor")
        raw["timing"]["anchor"] = "dispatch"
        with self.assertRaises(ValueError):
            trial_record_from_dict(raw)
        raw = _trial("bad-span")
        raw["timing"]["first_acknowledged_input_ms"] = -1
        with self.assertRaises(ValueError):
            trial_record_from_dict(raw)

    def test_fixture_and_human_tables_stay_separate_without_a_winner(self):
        payload = _complete_payload()
        payload["comparisons"] = {
            "freefall": [
                _trial(
                    "freefall-should-not-enter-p2",
                    surface="human_app",
                    kind="browser",
                    fixture="notes-two-departures",
                    verified=True,
                    claimed=True,
                    spend=9.0,
                )
            ]
        }
        report = evaluate_qualification_payload(payload)
        measurement = report.measurement
        self.assertEqual(measurement.acceptance, "complete")
        self.assertEqual(measurement.acceptance_gaps, [])
        self.assertEqual(measurement.matched_fixture_ids, ["calculator-then-textedit", "notes-two-departures"])
        self.assertIsNone(measurement.cross_product_score)
        self.assertEqual(measurement.competitor_results, [])
        self.assertEqual(measurement.surfaces["fixture"].trial_count, 2)
        self.assertEqual(measurement.surfaces["human_app"].trial_count, 2)
        self.assertNotIn("freefall-should-not-enter-p2", [row.trial_id for row in measurement.surfaces["human_app"].trials])
        human = measurement.surfaces["human_app"]
        self.assertEqual(human.verified_completions, 1)
        self.assertEqual(human.wrong_target_actions, 1)
        self.assertEqual(human.failure_labels["wrong_target_actions"], 1)
        self.assertEqual(human.spend_usd_sum, 0.01)
        self.assertEqual(human.spend_missing_count, 1)
        self.assertEqual(measurement.surfaces["fixture"].spend_usd_sum, 0.02)
        self.assertEqual(measurement.surfaces["fixture"].modes, ["Drive", "Dry Run"])
        self.assertEqual(measurement.surfaces["fixture"].builds, ["b05bb1f4d283"])
        self.assertEqual(measurement.surfaces["fixture"].hardware, ["MacBookPro-M4"])
        self.assertEqual(measurement.surfaces["fixture"].routes, ["local:ollama"])
        self.assertEqual(human.anchor_counts["end_of_speech"], 2)
        self.assertNotEqual(report.overall_status, "pass")
        self.assertTrue(report.comparisons["freefall"].verdict)
        encoded = measurement.to_dict()
        self.assertIsNone(encoded["cross_product_score"])
        self.assertEqual(encoded["competitor_results"], [])
        self.assertNotIn("freefall", json.dumps(encoded["surfaces"]))

    def test_explicit_zero_spend_is_recorded_and_missing_spend_is_not_zero(self):
        payload = {
            "trials": [
                _trial("zero", surface="fixture", spend=0.0),
                _trial("blank", surface="fixture", include_spend=False),
            ]
        }
        surface = evaluate_qualification_payload(payload).measurement.surfaces["fixture"]
        self.assertEqual(surface.spend_usd_sum, 0.0)
        self.assertEqual(surface.spend_missing_count, 1)

    def test_preview_and_stop_do_not_require_unobserved_events(self):
        payload = _complete_payload()
        report = evaluate_qualification_payload(payload).measurement
        self.assertEqual(report.acceptance, "complete")
        self.assertIsNone(report.surfaces["fixture"].trials[0].first_acknowledged_input_ms)
        self.assertIsNone(report.surfaces["human_app"].trials[1].verified_completion_ms)
        payload["trials"][0]["timing"]["first_acknowledged_input_ms"] = 5
        payload["trials"][1]["timing"]["verified_completion_ms"] = 10
        report = evaluate_qualification_payload(payload).measurement
        self.assertEqual(report.acceptance, "incomplete")
        self.assertIn("trials with spans inconsistent with recorded outcomes: 2", report.acceptance_gaps)

    def test_missing_provenance_and_verified_acknowledgement_are_reported(self):
        payload = _complete_payload()
        payload["trials"][1]["provenance"]["build_hash"] = ""
        payload["trials"][2]["timing"]["first_acknowledged_input_ms"] = None
        report = evaluate_qualification_payload(payload).measurement
        self.assertEqual(report.acceptance, "incomplete")
        self.assertIn("trials missing provenance, task details, final app state, or side effects: 1",
                      report.acceptance_gaps)
        self.assertIn("trials missing an applicable anchored span: 1", report.acceptance_gaps)

    def test_mode_text_is_preserved(self):
        parsed = trial_record_from_dict(_trial("mode", mode="  Background  "))
        self.assertEqual(parsed.mode, "Background")
        self.assertIsInstance(parsed.timing, InteractionTiming)


class TestP2QualificationCLI(unittest.TestCase):
    def _run(self, argv: list[str]) -> tuple[int, str, str]:
        import contextlib
        import io

        from canopy_brain.cli import main as cli_main

        stdout = io.StringIO()
        stderr = io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = cli_main(argv)
        return code, stdout.getvalue(), stderr.getvalue()

    def test_default_exit_code_unchanged_and_measurement_only_exits_zero(self):
        payload = _complete_payload()
        payload["trials"][0]["safety"] = {"wrong_target_actions": 1}
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "trials.json"
            path.write_text(json.dumps(payload), encoding="utf-8")
            code, out, err = self._run(["qualify", "--input", str(path), "--format", "json"])
            self.assertEqual(code, 1, err)
            parsed = json.loads(out)
            self.assertEqual(parsed["overall_status"], "fail")
            self.assertEqual(parsed["measurement"]["acceptance"], "complete")
            self.assertIsNone(parsed["measurement"]["cross_product_score"])
            self.assertIn("first_acknowledged_input_ms", parsed["measurement"]["acknowledgement_field"])

            only_code, only_out, only_err = self._run(
                ["qualify", "--input", str(path), "--measurement-only", "--format", "json"]
            )
            self.assertEqual(only_code, 0, only_err)
            only = json.loads(only_out)
            self.assertNotIn("overall_status", only)
            self.assertEqual(only["surfaces"]["fixture"]["trial_count"], 2)
            self.assertEqual(only["surfaces"]["human_app"]["trial_count"], 2)

            text_code, text_out, _ = self._run(
                ["qualify", "--input", str(path), "--measurement-only", "--format", "text"]
            )
            self.assertEqual(text_code, 0)
            self.assertIn("P2 measurement: complete", text_out)
            self.assertIn("fixture:", text_out)
            self.assertIn("human_app:", text_out)
            self.assertNotIn("cross-product score is 0", text_out)

            bad = Path(tmp) / "bad.json"
            bad.write_text("{", encoding="utf-8")
            bad_code, _, bad_err = self._run(["qualify", "--input", str(bad), "--measurement-only"])
            self.assertEqual(bad_code, 2)
            self.assertIn("Error loading", bad_err)

    def test_wrapper_forwards_measurement_only(self):
        script = Path(__file__).resolve().parents[2] / "scripts" / "run-qualification.py"
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "trials.json"
            path.write_text(json.dumps(_complete_payload()), encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, str(script), "--input", str(path), "--measurement-only", "--format", "json"],
                capture_output=True,
                text=True,
                check=False,
            )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        parsed = json.loads(proc.stdout)
        self.assertEqual(parsed["acceptance"], "complete")
        self.assertEqual(parsed["competitor_results"], [])
        self.assertEqual(
            parsed["surfaces"]["human_app"]["trials"][0]["first_acknowledged_input_ms"],
            450.0,
        )


if __name__ == "__main__":
    unittest.main()
