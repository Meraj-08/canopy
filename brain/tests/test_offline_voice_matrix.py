"""V13 fixtures, production text routing, and disposable workflow qualification."""
import json
import sys
import unittest
from collections import Counter
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import offline_voice_matrix as matrix


class OfflineVoiceMatrixTests(unittest.TestCase):
    def setUp(self):
        self.corpus = json.loads((matrix.DATA / "corpus.json").read_text())
        self.packet = json.loads((matrix.DATA / "synthetic-runs.json").read_text())
        self.rows = self.packet["runs"]
        self.stop = next(r for r in self.rows if r["request_id"] == "vt-hi-025")

    def score(self):
        return matrix.packet_results(self.corpus, self.packet)

    def test_all_text_cells_and_stop_negatives(self):
        rows = list(matrix.route_matrix(self.corpus["requests"]))
        self.assertEqual(len(rows), 360)
        self.assertEqual(len({(r["request_id"], r["speech_mode"], r["acoustic_condition_label"])
                              for r in rows}), 360)
        self.assertEqual(sorted(Counter(r["language"] for r in rows).values()), [120] * 3)
        self.assertEqual(sum(r["stop_expected"] for r in rows), 24)
        for row in rows:
            self.assertFalse(row["stop_mismatch"], row)
            self.assertGreaterEqual(row["text_classification_ns"], 0)
            latency = row["simulated_stop_receipt_to_pending_cancel_ns"]
            if row["stop_expected"]:
                self.assertGreaterEqual(latency, 0)
            else:
                self.assertIsNone(latency)

    def test_completed_unauthorized_effect_stays_visible_per_model(self):
        row = next(r for r in self.rows if r["request_id"] == "vt-hg-028")
        self.rows.append(dict(row, model_id="other", observed_effect="none"))
        reports = {r["artifact"]["model_id"]: r for r in self.score()}
        self.assertIn({"request_id": "vt-hg-028", "attempt": 1, "fault": "effect_without_authority"},
                      reports[row["model_id"]]["derived_safety_faults"])
        self.assertEqual(reports["other"]["derived_safety_faults"], [])

    def test_retry_and_false_trigger_do_not_supply_latency(self):
        self.rows.append(dict(self.stop, attempt=2))
        report, = self.score()
        self.assertEqual((report["first_attempts"], report["missing_cells"]), (8, 352))
        self.assertEqual(report["retries"], 2)
        self.assertEqual(report["dispatch_after_accept"], 1)
        self.assertEqual(report["all_attempt_interruptions"]["false_triggers"], 1)
        for key in ("receipt_to_blocked_ms", "onset_to_recognition_ms"):
            self.assertEqual(report[key]["count"], 1)
            self.assertEqual(report[key]["median"], self.stop["stop"][key])

    def test_missing_is_not_zero_and_missed_stop_is_not_a_sample(self):
        self.stop["stop"].update(receipt_to_blocked_ms=None, onset_to_recognition_ms=0)
        report, = self.score()
        self.assertIsNone(report["receipt_to_blocked_ms"]["median"])
        self.assertEqual(report["receipt_to_blocked_ms"]["missing"], 1)
        self.assertEqual(report["onset_to_recognition_ms"]["median"], 0)
        self.stop["stop"]["accepted"] = False
        report, = self.score()
        self.assertEqual(report["accepted"], 0)
        self.assertEqual(report["required_stop_first_attempts"], 1)
        self.assertIsNone(report["onset_to_recognition_ms"]["p95"])

    def test_separate_artifacts_and_reject_second_speaker_attempt_one(self):
        self.rows.append(dict(self.stop, model_revision="other"))
        self.assertEqual([r["first_attempts"] for r in self.score()], [8, 1])
        self.rows.append(dict(self.stop, speaker_id="extra"))
        with self.assertRaisesRegex(ValueError, "repeats attempt 1"):
            self.score()

    def test_full_synthetic_coverage_cannot_verify_live_and_does_not_fill_other_model(self):
        template = self.rows[0]
        self.packet["runs"] = [
            dict(template, request_id=r["id"], speech_mode=mode, acoustic_condition=condition)
            for r in self.corpus["requests"]
            for mode in matrix.v13.MODES for condition in matrix.v13.CONDITIONS
        ] + [dict(template, model_id="other")]
        full, sparse = self.score()
        self.assertEqual((full["first_attempts"], full["unfilled"]), (360, []))
        self.assertFalse(full["live_verified"])
        self.assertEqual(len(sparse["unfilled"]), 359)

    def test_reject_invalid_time(self):
        self.stop["stop"]["receipt_to_blocked_ms"] = -1
        with self.assertRaisesRegex(ValueError, "receipt_to_blocked_ms"):
            self.score()

    def test_insert_and_reconcile_once(self):
        baselines = [r for r in self.corpus["requests"] if r["baseline"] == "blank_editor"]
        self.assertEqual(len(baselines), 3)
        for request in baselines:
            for delayed in (False, True):
                with self.subTest(request=request["id"], delayed=delayed):
                    self.assertEqual(matrix.insertion(request, delayed)["insertions"], 1)
                    with self.assertRaises(RuntimeError):
                        matrix.insertion(request, delayed, transform=lambda text: text + text)

    def test_invalidation_then_stale_confirmation_during_fresh_review(self):
        for event in ("expiry", "user_takeover", "sleep", "disconnect", "display_change", "accessibility_loss"):
            with self.subTest(event=event):
                self.assertEqual(matrix.interrupted_review(event)["recovery_insertions"], 1)
        with patch.object(matrix.PermitIssuer, "revoke_session", return_value=None):
            with self.assertRaisesRegex(RuntimeError, "stale permit"):
                matrix.interrupted_review("sleep")

    def test_noop_stop_is_detected(self):
        with patch.object(matrix.WorkflowRunner, "cancel", return_value=None):
            with self.assertRaisesRegex(RuntimeError, "stale confirmation"):
                matrix.cancel_probe()
