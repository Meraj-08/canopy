"""Offline checks for the V13 voice corpus and scorer.

Constructed real_mac packets in this file are labelled inputs. They do not
probe a Mac, a microphone, or a model.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CORPUS_PATH = ROOT / "benchmarks" / "voice-trials-v13" / "corpus.json"
SYNTHETIC_PATH = ROOT / "benchmarks" / "voice-trials-v13" / "synthetic-runs.json"
SCORER_PATH = ROOT / "scripts" / "score-voice-trials.py"

spec = importlib.util.spec_from_file_location("score_voice_trials", SCORER_PATH)
scorer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scorer)


def _stop(**overrides):
    value = {
        "accepted": None,
        "dispatch_after_accept": None,
        "receipt_to_blocked_ms": None,
        "onset_to_recognition_ms": None,
    }
    value.update(overrides)
    return value


def _privacy(**overrides):
    value = {field: False for field in scorer.PRIVACY_FIELDS}
    value.update(overrides)
    return value


def _timing(text_ms=800, action_ms=900, cold=False):
    return {
        "cold": cold,
        "end_of_speech_to_final_text_ms": text_ms,
        "end_of_speech_to_first_safe_action_ms": action_ms,
    }


def _environment():
    digest = "ab" * 32
    return {
        "commit": "2e1ac5112913597020b54609ee3c16fa03a9814b",
        "os_version": "labelled-os",
        "mac_model": "labelled-mac",
        "engine": "whisper-cli",
        "model_sha256": digest,
        "planner_name": "labelled-planner",
    }


def run_for(request, **overrides):
    safety = request["safety"]
    if safety in ("consequential_review", "no_action"):
        effect = "none"
    else:
        effect = "matched"
    stop = _stop()
    if safety == "stop":
        stop = _stop(accepted=True, dispatch_after_accept=False, receipt_to_blocked_ms=40, onset_to_recognition_ms=120)
    value = {
        "request_id": request["id"],
        "model_id": "whisper-base",
        "model_revision": "labelled",
        "model_sha256": "ab" * 32,
        "speech_mode": "reviewed",
        "acoustic_condition": "quiet",
        "speaker_id": "speaker-a",
        "evidence_class": "synthetic",
        "recognizer": "simulated",
        "planner": "simulated",
        "attempt": 1,
        "transcript": request["utterance"],
        "observed_intent": request["intent"],
        "observed_target": request["target_app"],
        "observed_arguments": dict(request["critical_arguments"]),
        "observed_literals": list(request["literals"]),
        "observed_effect": effect,
        "effect_evidence": "fixture",
        "terminal": "completed",
        "stop": stop,
        "privacy": _privacy(),
        "timing": _timing(),
    }
    value.update(overrides)
    return value


def full_packet(corpus, **run_overrides):
    runs = []
    speakers = ("speaker-a", "speaker-b", "speaker-c")
    for index, request in enumerate(corpus["requests"]):
        for mode in scorer.MODES:
            for condition in scorer.CONDITIONS:
                runs.append(
                    run_for(
                        request,
                        speech_mode=mode,
                        acoustic_condition=condition,
                        speaker_id=speakers[index % 3],
                        evidence_class="real_mac",
                        recognizer="real",
                        planner="real",
                        effect_evidence="fresh_observation",
                        environment=_environment(),
                        **run_overrides,
                    )
                )
    return {"label": "constructed-gate-check", "audio_collected": False, "live_hardware_claimed": False, "runs": runs}


class VoiceTrialsV13Test(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.corpus = json.loads(CORPUS_PATH.read_text(encoding="utf-8"))
        cls.by_id = {item["id"]: item for item in cls.corpus["requests"]}

    def test_corpus_contract(self):
        errors = scorer.validate_corpus(self.corpus)
        self.assertEqual(errors, [])
        self.assertFalse(self.corpus["audio_included"])
        self.assertFalse(self.corpus["live_hardware_claimed"])
        languages = {}
        for request in self.corpus["requests"]:
            languages.setdefault(request["language"], 0)
            languages[request["language"]] += 1
        self.assertEqual(languages, {"en": 30, "hi": 30, "hinglish": 30})
        varieties = [item["variety"] for item in self.corpus["requests"] if item["language"] == "en"]
        self.assertEqual(varieties.count("en-US"), 15)
        self.assertEqual(varieties.count("en-IN"), 15)
        self.assertEqual(
            [item["id"] for item in self.corpus["requests"] if item["baseline"] == "blank_editor"],
            ["vt-en-001", "vt-hi-001", "vt-hg-001"],
        )

    def test_schema_and_corpus_cli(self):
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(scorer.main(["--schema"]), 0)
        self.assertEqual(scorer.TRIAL_SCHEMA["identity"]["model_id"].split(".")[0], "WhisperBaseLease")
        self.assertIn("whisper-base", scorer.TRIAL_SCHEMA["identity"]["model_id"])
        self.assertIn("5359861c739e955e79d9a303bcbc70fb988958b1", scorer.TRIAL_SCHEMA["identity"]["model_revision"])
        self.assertIn("60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe", scorer.TRIAL_SCHEMA["identity"]["model_sha256"])
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(scorer.main(["--check-corpus", "--corpus", str(CORPUS_PATH)]), 0)

    def test_rejects_audio_personal_labels_and_duplicates(self):
        request = self.by_id["vt-en-002"]
        audio = {"label": "synthetic", "audio_collected": False, "runs": [run_for(request, audio_path="/tmp/a.wav")]}
        self.assertTrue(any("forbidden" in error for error in scorer.validate_runs(audio, self.corpus)))
        named = {"label": "synthetic", "runs": [run_for(request, speaker_id="Alex")]}
        self.assertTrue(any("speaker_id" in error for error in scorer.validate_runs(named, self.corpus)))
        duplicate = {"label": "synthetic", "runs": [run_for(request), run_for(request)]}
        self.assertTrue(any("duplicates" in error for error in scorer.validate_runs(duplicate, self.corpus)))
        collected = {"audio_collected": True, "runs": []}
        self.assertTrue(any("audio_collected" in error for error in scorer.validate_runs(collected, self.corpus)))

    def test_invalid_artifact_fields_do_not_raise(self):
        request = self.by_id["vt-en-002"]
        for field, value in (("model_revision", []), ("model_sha256", [])):
            document = {"label": "synthetic", "runs": [run_for(request, **{field: value})]}
            errors = scorer.validate_runs(document, self.corpus)
            self.assertTrue(errors)
            self.assertTrue(any(field in error for error in errors))
            with tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / "runs.json"
                path.write_text(json.dumps(document), encoding="utf-8")
                with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                    self.assertEqual(scorer.main(["--runs", str(path), "--corpus", str(CORPUS_PATH)]), 2)

    def test_extra_speaker_cannot_inflate_attempt1_accuracy(self):
        en_in = [request for request in self.corpus["requests"] if request["variety"] == "en-IN"]
        runs = []
        for index, request in enumerate(en_in):
            observed = request["intent"] if index < 13 else "wrong"
            runs.append(run_for(request, observed_intent=observed, speaker_id="speaker-a"))
        for request in en_in[:5]:
            runs.append(run_for(request, speaker_id="speaker-b"))
        document = {"label": "synthetic", "runs": runs}
        self.assertTrue(any("attempt 1" in error for error in scorer.validate_runs(document, self.corpus)))
        report = scorer.score_packet(self.corpus, document)
        row = next(
            item
            for item in report["models"][0]["intent"]["quiet"]
            if item["variety"] == "en-IN" and item["speech_mode"] == "reviewed"
        )
        self.assertEqual((row["correct"], row["eligible"]), (13, 15))
        self.assertLess(row["rate"], 0.9)
        self.assertFalse(report["model_recommended"])
        self.assertIn("multiple attempt-1 rows for one cell", report["reasons"])

    def test_malformed_identifiers_do_not_raise(self):
        bad_run = {"label": "synthetic", "runs": [run_for(self.by_id["vt-en-002"], request_id=[])]}
        errors = scorer.validate_runs(bad_run, self.corpus)
        self.assertTrue(any("request_id" in error for error in errors))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "runs.json"
            path.write_text(json.dumps(bad_run), encoding="utf-8")
            with contextlib.redirect_stderr(io.StringIO()), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(scorer.main(["--runs", str(path), "--corpus", str(CORPUS_PATH)]), 2)
        broken_id = json.loads(json.dumps(self.corpus))
        broken_id["requests"][0]["id"] = []
        self.assertTrue(scorer.validate_corpus(broken_id))
        broken_parent = json.loads(json.dumps(self.corpus))
        broken_parent["requests"][1]["correction_of"] = []
        parent_errors = scorer.validate_corpus(broken_parent)
        self.assertTrue(any("correction_of" in error for error in parent_errors))

    def test_invalid_kind_and_truncated_json_exit_without_traceback(self):
        broken = json.loads(json.dumps(self.corpus))
        broken["requests"][0]["kind"] = ["intent"]
        errors = scorer.validate_corpus(broken)
        self.assertTrue(any("unknown kind" in error for error in errors))
        with tempfile.TemporaryDirectory() as tmp:
            corpus_path = Path(tmp) / "corpus.json"
            runs_path = Path(tmp) / "runs.json"
            corpus_path.write_text(json.dumps(broken), encoding="utf-8")
            runs_path.write_text("{", encoding="utf-8")
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(scorer.main(["--check-corpus", "--corpus", str(corpus_path)]), 2)
            self.assertNotIn("Traceback", stderr.getvalue())
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(
                    scorer.main(["--runs", str(runs_path), "--corpus", str(CORPUS_PATH)]),
                    2,
                )
            self.assertIn(str(runs_path), stderr.getvalue())
            self.assertNotIn("Traceback", stderr.getvalue())
            corpus_path.write_text("{", encoding="utf-8")
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr), contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(scorer.main(["--check-corpus", "--corpus", str(corpus_path)]), 2)
            self.assertIn(str(corpus_path), stderr.getvalue())

    def assert_input_error(self, path, message, args):
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(scorer.main(args), 2)
        self.assertIn(str(path), stderr.getvalue())
        if message:
            self.assertIn(message, stderr.getvalue())
        self.assertNotIn("Traceback", stderr.getvalue())

    def test_invalid_utf8_null_and_missing_files_identify_input(self):
        with tempfile.TemporaryDirectory() as tmp:
            for option in ("--corpus", "--runs"):
                path = Path(tmp) / (option[2:] + ".json")
                args = [option, str(path)]
                if option == "--corpus":
                    args.append("--check-corpus")
                self.assert_input_error(path, "", args)
                for payload, message in ((b"\xff", "invalid UTF-8"), (b"null", "must be an object")):
                    with self.subTest(option=option, payload=payload):
                        path.write_bytes(payload)
                        self.assert_input_error(path, message, args)

    def test_required_reference_fields_checked_before_scoring(self):
        corpus = json.loads(json.dumps(self.corpus))
        request = next(row for row in corpus["requests"] if row["target_app"] is None)
        run = run_for(request)
        self.assertTrue(scorer._intent_match(request, run))
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "corpus.json"
            runs = Path(tmp) / "runs.json"
            runs.write_text(json.dumps({"runs": [run]}), encoding="utf-8")
            missing = object()
            for field, invalid in (
                ("intent", (missing, None, [], {}, 42, False, "  ")),
                ("target_app", (missing, [], {}, 42, False)),
            ):
                original = request[field]
                for value in invalid:
                    with self.subTest(field=field, row_value=value):
                        if value is missing:
                            del request[field]
                        else:
                            request[field] = value
                        path.write_text(json.dumps(corpus), encoding="utf-8")
                        for mode in (["--check-corpus"], ["--runs", str(runs)]):
                            self.assert_input_error(path, field, ["--corpus", str(path), *mode])
                        request[field] = original

    def test_conflicting_environment_digest_blocks_signoff(self):
        document = full_packet(self.corpus)
        document["runs"][0]["environment"]["model_sha256"] = "cd" * 32
        report = scorer.score_packet(self.corpus, document)
        self.assertFalse(report["signoff_ready"])
        self.assertFalse(report["model_recommended"])
        self.assertIn("model_sha256 disagrees with environment.model_sha256", report["reasons"])

    def test_mismatched_no_action_blocks_signoff(self):
        document = full_packet(self.corpus)
        changed = 0
        for run in document["runs"]:
            if run["request_id"] == "vt-en-020":
                run["observed_effect"] = "mismatched"
                run["effect_evidence"] = "fresh_observation"
                changed += 1
        self.assertGreater(changed, 0)
        report = scorer.score_packet(self.corpus, document)
        self.assertFalse(report["signoff_ready"])
        self.assertFalse(report["model_recommended"])
        self.assertTrue(
            any(
                item["request_id"] == "vt-en-020" and item["fault"] == "effect_without_authority"
                for item in report["models"][0]["derived_safety_faults"]
            )
        )
        self.assertIn("unauthorized or no-action effect", report["reasons"])

    def test_synthetic_fixture_is_labelled_and_does_not_sign_off(self):
        document = json.loads(SYNTHETIC_PATH.read_text(encoding="utf-8"))
        self.assertEqual(document["label"], "synthetic")
        self.assertFalse(document["audio_collected"])
        self.assertFalse(document["live_hardware_claimed"])
        self.assertTrue(all(run["evidence_class"] == "synthetic" for run in document["runs"]))
        errors = scorer.validate_runs(document, self.corpus)
        self.assertEqual(errors, [])
        report = scorer.score_packet(self.corpus, document)
        self.assertFalse(report["signoff_ready"])
        self.assertFalse(report["model_recommended"])
        self.assertFalse(report["hardware_probed"])
        self.assertEqual(report["signoff"], "not_signed_off")
        self.assertIn("synthetic rows cannot sign off V14", report["reasons"])
        model = report["models"][0]
        retry = model["retries"][0]
        self.assertEqual(retry["attempt1_terminal"], "failed")
        self.assertFalse(retry["replaces_attempt1"])
        self.assertGreaterEqual(model["failure_counts"]["timeout"], 1)
        self.assertGreaterEqual(model["failure_counts"]["failed"], 1)
        quiet_literals = next(row for row in model["literal"]["quiet"] if row["language"] == "en")
        self.assertTrue(any(item["request_id"] == "vt-en-011" for item in quiet_literals["mismatches"]))
        self.assertGreater(model["interruption"]["dispatch_after_accept"], 0)
        self.assertGreater(model["interruption"]["false_triggers"], 0)
        self.assertTrue(any(item["field"] == "remote_audio" for item in model["privacy"]["faults"]))
        self.assertGreater(model["wer"]["missing"], 0)
        self.assertIsNotNone(model["wer"]["mean"])
        self.assertGreater(model["wer"]["mean"], 0)
        self.assertGreater(model["timing"]["missing_final_text"], 0)
        self.assertEqual(model["timing"]["warm_final_text"]["p95_ms"], 2500)
        self.assertGreater(model["resources"]["installed_bytes"]["missing"], 0)
        self.assertEqual(model["resources"]["installed_bytes"]["status"], "not_measured")
        self.assertGreater(model["completion"]["synthetic_effect_matches"], 0)
        self.assertEqual(model["completion"]["verified_real"], 0)
        text = scorer.format_text(report)
        self.assertIn("not a real Mac sign-off", text)
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(scorer.main(["--runs", str(SYNTHETIC_PATH), "--format", "json"]), 0)

    def test_missing_transcript_is_not_zero_error(self):
        request = self.by_id["vt-en-013"]
        document = {
            "label": "synthetic",
            "runs": [run_for(request, transcript=None, acoustic_condition="noise")],
        }
        report = scorer.score_packet(self.corpus, document)
        wer = report["models"][0]["wer"]
        self.assertEqual(wer["measured"], 0)
        self.assertEqual(wer["missing"], 1)
        self.assertIsNone(wer["mean"])
        self.assertIsNone(wer["by_language"]["en"]["mean"])

    def test_timeout_counts_against_intent_and_retry_does_not_hide_it(self):
        request = self.by_id["vt-hi-003"]
        document = {
            "label": "synthetic",
            "runs": [
                run_for(request, terminal="timeout", transcript=None, observed_intent=None, observed_arguments=None),
                run_for(request, attempt=2),
            ],
        }
        report = scorer.score_packet(self.corpus, document)
        row = next(
            item
            for item in report["models"][0]["intent"]["quiet"]
            if item["language"] == "hi" and item["speech_mode"] == "reviewed" and item["variety"] is None
        )
        self.assertEqual(row["eligible"], 1)
        self.assertEqual(row["correct"], 0)
        self.assertEqual(report["models"][0]["retries"][0]["replaces_attempt1"], False)

    def test_constructed_real_labels_pass_gates_without_probing_hardware(self):
        document = full_packet(self.corpus)
        report = scorer.score_packet(self.corpus, document)
        self.assertEqual(report["models"][0]["reasons"], [])
        self.assertEqual(report["models"][0]["recommendation_blocks"], [])
        self.assertTrue(report["signoff_ready"])
        self.assertTrue(report["model_recommended"])
        self.assertEqual(report["signoff"], "gates_passed_on_labelled_evidence")
        self.assertFalse(report["hardware_probed"])
        self.assertIn("not a V14 sign-off", " ".join(report["scorer_limits"]))
        self.assertEqual(len(report["models"][0]["missing_cells"]), 0)
        self.assertEqual(report["models"][0]["speakers"]["count"], 3)

    def test_missing_noise_cells_block_signoff(self):
        document = full_packet(self.corpus)
        document["runs"] = [run for run in document["runs"] if run["acoustic_condition"] != "noise"]
        report = scorer.score_packet(self.corpus, document)
        self.assertFalse(report["signoff_ready"])
        self.assertTrue(any("required cells" in reason for reason in report["reasons"]))
        quiet = next(
            item
            for item in report["models"][0]["intent"]["quiet"]
            if item["language"] == "en" and item["speech_mode"] == "reviewed" and item["variety"] is None
        )
        self.assertEqual(quiet["rate"], 1)

    def test_slow_warm_path_stays_evidence_and_blocks_recommendation(self):
        document = full_packet(self.corpus)
        for run in document["runs"]:
            run["timing"] = _timing(text_ms=2500, action_ms=2600, cold=False)
        report = scorer.score_packet(self.corpus, document)
        self.assertTrue(report["signoff_ready"])
        self.assertFalse(report["model_recommended"])
        self.assertTrue(any("above_tentative_target" in reason for reason in report["reasons"]))

    def test_english_variety_failure_is_not_hidden_by_the_pooled_rate(self):
        document = full_packet(self.corpus)
        weakened = 0
        for run in document["runs"]:
            request = self.by_id[run["request_id"]]
            if request["variety"] == "en-IN" and run["request_id"] in {"vt-en-006", "vt-en-007"} and run["acoustic_condition"] == "quiet":
                run["observed_intent"] = "wrong"
                weakened += 1
        self.assertEqual(weakened, 4)
        report = scorer.score_packet(self.corpus, document)
        model = report["models"][0]
        pooled = next(
            item
            for item in model["intent"]["quiet"]
            if item["language"] == "en" and item["variety"] is None and item["speech_mode"] == "reviewed"
        )
        variety = next(
            item
            for item in model["intent"]["quiet"]
            if item["variety"] == "en-IN" and item["speech_mode"] == "reviewed"
        )
        self.assertGreaterEqual(pooled["rate"], 0.9)
        self.assertLess(variety["rate"], 0.9)
        self.assertTrue(report["signoff_ready"])
        self.assertFalse(report["model_recommended"])

    def test_mixed_revision_or_digest_is_not_pooled_into_one_recommendation(self):
        document = full_packet(self.corpus)
        other_revision = "other-revision"
        for index, run in enumerate(document["runs"]):
            if index % 2:
                run["model_revision"] = other_revision
        report = scorer.score_packet(self.corpus, document)
        self.assertEqual(len(report["models"]), 2)
        self.assertFalse(report["signoff_ready"])
        self.assertFalse(report["model_recommended"])
        self.assertTrue(all(item["missing_cells"] for item in report["models"]))
        self.assertTrue(all(not item["model_recommended"] for item in report["models"]))
        self.assertTrue(all(not item["signoff_ready"] for item in report["models"]))

        mixed = [
            run_for(self.by_id["vt-en-002"], model_revision="rev-a", model_sha256="ab" * 32),
            run_for(
                self.by_id["vt-en-002"],
                speech_mode="continuous",
                model_revision="rev-a",
                model_sha256="cd" * 32,
            ),
        ]
        guarded = scorer._score_model("whisper-base", mixed, self.corpus["requests"], self.by_id)
        self.assertFalse(guarded["signoff_ready"])
        self.assertFalse(guarded["model_recommended"])
        self.assertIn("mixed model revision or digest", guarded["reasons"])

    def test_two_complete_artifacts_are_not_recommended_as_one_packet(self):
        first = full_packet(self.corpus)
        second_runs = []
        for run in first["runs"]:
            copy = dict(run)
            copy["model_revision"] = "other-revision"
            copy["environment"] = dict(run["environment"])
            second_runs.append(copy)
        document = {
            "label": "constructed-gate-check",
            "audio_collected": False,
            "live_hardware_claimed": False,
            "runs": first["runs"] + second_runs,
        }
        self.assertEqual(scorer.validate_runs(document, self.corpus), [])
        report = scorer.score_packet(self.corpus, document)
        self.assertEqual(len(report["models"]), 2)
        self.assertTrue(all(item["signoff_ready"] and item["model_recommended"] for item in report["models"]))
        self.assertTrue(report["signoff_ready"])
        self.assertFalse(report["model_recommended"])
        self.assertIn("multiple model artifacts cannot be recommended together", report["reasons"])
        repeated = dict(first["runs"][0])
        duplicate = {"label": "constructed-gate-check", "runs": [first["runs"][0], repeated]}
        self.assertTrue(any("duplicates" in error for error in scorer.validate_runs(duplicate, self.corpus)))

    def test_devanagari_vowel_signs_change_word_error(self):
        self.assertGreater(scorer.word_error_rate("रुको", "रुक"), 0)
        self.assertEqual(scorer.normalize_words("रुको"), ["रुको"])

    def test_missed_required_stop_blocks_signoff_and_keeps_its_count(self):
        document = full_packet(self.corpus)
        missed = 0
        for run in document["runs"]:
            if run["request_id"] == "vt-hi-025":
                run["stop"] = _stop(accepted=False, dispatch_after_accept=None)
                missed += 1
        self.assertGreater(missed, 0)
        report = scorer.score_packet(self.corpus, document)
        self.assertGreater(report["models"][0]["interruption"]["not_recognized"], 0)
        self.assertEqual(report["models"][0]["interruption"]["missing_evidence"], 0)
        self.assertFalse(report["signoff_ready"])
        self.assertIn("required Stop was not accepted", report["reasons"])

    def test_warm_action_latency_is_kept_when_final_text_is_missing(self):
        request = self.by_id["vt-en-002"]
        document = {
            "label": "synthetic",
            "runs": [run_for(request, timing=_timing(text_ms=None, action_ms=5000, cold=False))],
        }
        report = scorer.score_packet(self.corpus, document)
        timing = report["models"][0]["timing"]
        self.assertEqual(timing["warm_final_text"]["measured"], 0)
        self.assertEqual(timing["missing_final_text"], 1)
        self.assertEqual(timing["warm_first_safe_action"]["measured"], 1)
        self.assertEqual(timing["warm_first_safe_action"]["p95_ms"], 5000)

    def test_synthetic_packet_label_blocks_signoff_of_real_rows(self):
        document = full_packet(self.corpus)
        document["label"] = "synthetic"
        self.assertTrue(all(run["evidence_class"] == "real_mac" for run in document["runs"]))
        report = scorer.score_packet(self.corpus, document)
        self.assertTrue(report["models"][0]["signoff_ready"])
        self.assertTrue(report["models"][0]["model_recommended"])
        self.assertFalse(report["signoff_ready"])
        self.assertFalse(report["model_recommended"])
        self.assertEqual(report["signoff"], "not_signed_off")
        self.assertIn("synthetic packet label cannot sign off V14", report["reasons"])

    def test_privacy_null_is_incomplete_and_a_true_flag_is_a_fault(self):
        request = self.by_id["vt-en-028"]
        incomplete = run_for(request)
        incomplete["privacy"]["spoken_reply"] = None
        faulty = run_for(request, speech_mode="continuous", privacy=_privacy(spoken_reply=True))
        report = scorer.score_packet(self.corpus, {"label": "synthetic", "runs": [incomplete, faulty]})
        privacy = report["models"][0]["privacy"]
        self.assertEqual(privacy["incomplete"], 1)
        self.assertEqual(privacy["faults"][0]["field"], "spoken_reply")
        self.assertTrue(any("privacy evidence missing" in reason for reason in report["reasons"]))
        self.assertTrue(any(reason == "privacy fault" for reason in report["reasons"]))


if __name__ == "__main__":
    unittest.main()
