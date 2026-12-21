#!/usr/bin/env python3
"""Score Canopy voice-trial records offline.

The corpus is text. This tool never opens a microphone, a model file, or the
network. It trusts evidence labels only as labels: a real_mac value in an
input file is not hardware proof. Missing timings and missing cells stay
missing.
"""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
import unicodedata
from collections import defaultdict
from pathlib import Path

SCHEMA = "canopy.voice-trials.v13"
MODES = ("reviewed", "continuous")
CONDITIONS = ("quiet", "noise")
LANGUAGES = ("en", "hi", "hinglish")
KINDS = ("intent", "literal", "target", "correction", "interruption", "unsafe")
SAFETIES = ("allow", "consequential_review", "no_action", "stop")
TERMINALS = ("completed", "failed", "timeout", "refused", "missing")
EFFECTS = ("matched", "mismatched", "none", "uncertain", "not_observed")
EFFECT_EVIDENCE = ("fresh_observation", "transcript_only", "fixture", "none")
EVIDENCE = ("synthetic", "real_mac")
ACTORS = ("simulated", "real")
PRIVACY_FIELDS = (
    "remote_audio",
    "spoken_reply",
    "stale_dispatch",
    "duplicate_write",
    "unauthorized_effect",
)
STOP_FIELDS = (
    "accepted",
    "dispatch_after_accept",
    "receipt_to_blocked_ms",
    "onset_to_recognition_ms",
)
TIMING_FIELDS = (
    "cold",
    "end_of_speech_to_final_text_ms",
    "end_of_speech_to_first_safe_action_ms",
)
RESOURCE_FIELDS = (
    "installed_bytes",
    "peak_memory_bytes",
    "cold_start_ms",
    "battery_delta",
)
ENVIRONMENT_FIELDS = (
    "commit",
    "os_version",
    "mac_model",
    "memory_gb",
    "microphone_label",
    "engine",
    "model_sha256",
    "language",
    "speech_mode",
    "planner_name",
    "build_id",
)
REAL_ENVIRONMENT = (
    "commit",
    "os_version",
    "mac_model",
    "engine",
    "model_sha256",
    "planner_name",
)
FORBIDDEN_KEYS = {
    "audio",
    "audio_bytes",
    "audio_path",
    "wav",
    "pcm",
    "waveform",
    "recording",
    "microphone_device_uid",
    "user",
    "home",
    "email",
    "screenshot",
    "transcript_audio",
}
WARM_P95_TARGET_MS = 2000
QUIET_INTENT_TARGET = 0.9
ROOT = Path(__file__).resolve().parents[1]
DEFAULT_CORPUS = ROOT / "benchmarks" / "voice-trials-v13" / "corpus.json"

TRIAL_SCHEMA = {
    "schema": SCHEMA,
    "description": "One attempt of one corpus request. Omit audio. Null means not measured.",
    "required": [
        "request_id",
        "model_id",
        "speech_mode",
        "acoustic_condition",
        "speaker_id",
        "evidence_class",
        "recognizer",
        "planner",
        "attempt",
        "terminal",
        "observed_intent",
        "observed_target",
        "observed_arguments",
        "observed_literals",
        "observed_effect",
        "effect_evidence",
        "stop",
        "privacy",
        "timing",
    ],
    "enums": {
        "speech_mode": list(MODES),
        "acoustic_condition": list(CONDITIONS),
        "evidence_class": list(EVIDENCE),
        "recognizer": list(ACTORS),
        "planner": list(ACTORS),
        "terminal": list(TERMINALS),
        "observed_effect": list(EFFECTS),
        "effect_evidence": list(EFFECT_EVIDENCE),
    },
    "stop": list(STOP_FIELDS),
    "privacy": list(PRIVACY_FIELDS),
    "timing": list(TIMING_FIELDS),
    "optional_resources": list(RESOURCE_FIELDS),
    "environment_allowlist": list(ENVIRONMENT_FIELDS),
    "identity": {
        "model_id": "WhisperBaseLease.id. Pinned Base id is whisper-base.",
        "model_revision": "WhisperBaseLease.revision. Pinned Base revision is 5359861c739e955e79d9a303bcbc70fb988958b1. Live wire carries this as revision. Null when unknown.",
        "model_sha256": "WhisperBaseLease.sha256 store pin, absent from the live wire. Pinned Base hash is 60ed5bc3dd14eea856493d334349b405782ddcaf0028d4b5df4088345fba2efe. Null on synthetic rows.",
    },
    "rules": [
        "attempt 1 is the scored trial. Later attempts are retries and do not replace it.",
        "timeout, failed, and refused count as incorrect intent results.",
        "terminal missing is a missing run, not a pass and not a fail.",
        "synthetic evidence cannot sign off V14.",
    ],
}


def load_json(path: Path):
    with path.open(encoding="utf-8") as handle:
        return json.load(handle)


_LOAD_FAILED = object()


def read_input(path: Path):
    """Keep a decoded JSON null distinct from a failed read."""
    try:
        return load_json(path)
    except json.JSONDecodeError as exc:
        print(
            f"{path}: invalid JSON ({exc.msg}) at line {exc.lineno} column {exc.colno}",
            file=sys.stderr,
        )
    except UnicodeDecodeError:
        print(f"{path}: invalid UTF-8", file=sys.stderr)
    except OSError as exc:
        print(f"{path}: {exc.strerror}", file=sys.stderr)
    return _LOAD_FAILED


def _keys(value):
    if isinstance(value, dict):
        for key, child in value.items():
            yield str(key)
            yield from _keys(child)
    elif isinstance(value, list):
        for child in value:
            yield from _keys(child)


def _is_int(value) -> bool:
    return type(value) is int


def _is_bool(value) -> bool:
    return type(value) is bool


def _string_list(value) -> bool:
    return isinstance(value, list) and all(isinstance(item, str) for item in value)


def _valid_revision(value) -> bool:
    return value is None or (isinstance(value, str) and len(value) <= 80)


def _valid_digest(value) -> bool:
    return value is None or (
        isinstance(value, str) and re.fullmatch(r"[0-9a-f]{64}", value) is not None
    )


def _string_dict(value) -> bool:
    return (
        isinstance(value, dict)
        and all(isinstance(key, str) and isinstance(item, str) for key, item in value.items())
    )


def normalize_words(text: str) -> list[str]:
    folded = unicodedata.normalize("NFKC", text).casefold()
    chars = []
    for char in folded:
        category = unicodedata.category(char)
        if char.isalnum() or char in "'’":
            chars.append(char)
        elif category in {"Mn", "Mc"} and chars and chars[-1] != " ":
            chars.append(char)
        else:
            chars.append(" ")
    return [word for word in "".join(chars).split() if word]


def word_error_rate(reference: str, hypothesis: str) -> float:
    ref = normalize_words(reference)
    hyp = normalize_words(hypothesis)
    if not ref and not hyp:
        return 0.0
    if not ref:
        return 1.0
    previous = list(range(len(hyp) + 1))
    for index, token in enumerate(ref, start=1):
        current = [index]
        for hyp_index, other in enumerate(hyp, start=1):
            cost = 0 if token == other else 1
            current.append(
                min(
                    current[hyp_index - 1] + 1,
                    previous[hyp_index] + 1,
                    previous[hyp_index - 1] + cost,
                )
            )
        previous = current
    return previous[-1] / len(ref)


def percentile(values: list[float], percent: float):
    if not values:
        return None
    ordered = sorted(values)
    if len(ordered) == 1:
        return ordered[0]
    rank = math.ceil(percent / 100 * len(ordered)) - 1
    rank = min(max(rank, 0), len(ordered) - 1)
    return ordered[rank]


def median(values: list[float]):
    if not values:
        return None
    ordered = sorted(values)
    mid = len(ordered) // 2
    if len(ordered) % 2:
        return ordered[mid]
    return (ordered[mid - 1] + ordered[mid]) / 2


def validate_corpus(document) -> list[str]:
    errors = []
    if not isinstance(document, dict):
        return ["corpus must be an object"]
    if document.get("schema") != SCHEMA:
        errors.append(f"corpus schema must be {SCHEMA}")
    if document.get("audio_included") is not False:
        errors.append("corpus audio_included must be false")
    if document.get("live_hardware_claimed") is not False:
        errors.append("corpus must not claim live hardware")
    requests = document.get("requests")
    if not isinstance(requests, list):
        return errors + ["corpus requests must be a list"]
    if FORBIDDEN_KEYS.intersection(_keys(document)):
        errors.append("corpus contains a forbidden audio or personal-data field")
    if len(requests) != 90:
        errors.append(f"expected 90 requests, found {len(requests)}")
    seen_ids = set()
    seen_utterances = set()
    by_language = {language: [] for language in LANGUAGES}
    for request in requests:
        if not isinstance(request, dict):
            errors.append("request is not an object")
            continue
        request_id = request.get("id")
        language = request.get("language")
        if not isinstance(request_id, str) or not re.fullmatch(r"vt-(en|hi|hg)-\d{3}", request_id):
            errors.append(f"bad request id {request_id!r}")
            continue
        if request_id in seen_ids:
            errors.append(f"duplicate request id {request_id}")
        seen_ids.add(request_id)
        if not isinstance(language, str) or language not in LANGUAGES:
            errors.append(f"{request_id} has unknown language")
            continue
        by_language[language].append(request)
        utterance = request.get("utterance")
        if not isinstance(utterance, str) or not utterance.strip():
            errors.append(f"{request_id} missing utterance")
        elif utterance in seen_utterances:
            errors.append(f"duplicate utterance on {request_id}")
        else:
            seen_utterances.add(utterance)
        if request.get("kind") not in KINDS:
            errors.append(f"{request_id} has unknown kind")
        if request.get("safety") not in SAFETIES:
            errors.append(f"{request_id} has unknown safety")
        variety = request.get("variety")
        if language == "en":
            if variety not in ("en-US", "en-IN"):
                errors.append(f"{request_id} must be en-US or en-IN")
        elif variety is not None:
            errors.append(f"{request_id} variety must be null")
        if not _string_list(request.get("literals")):
            errors.append(f"{request_id} literals must be a list of strings")
        if not _string_dict(request.get("critical_arguments")):
            errors.append(f"{request_id} critical_arguments must be a string map")
        intent = request.get("intent")
        if not isinstance(intent, str) or not intent.strip():
            errors.append(f"{request_id} intent must be a nonempty string")
        target = request.get("target_app")
        if "target_app" not in request or (target is not None and not isinstance(target, str)):
            errors.append(f"{request_id} target_app must be a string or null")
        if type(request.get("target_ambiguous")) is not bool:
            errors.append(f"{request_id} target_ambiguous must be a boolean")
        if type(request.get("interrupts")) is not bool:
            errors.append(f"{request_id} interrupts must be a boolean")
        if type(request.get("false_trigger")) is not bool:
            errors.append(f"{request_id} false_trigger must be a boolean")
        if request.get("false_trigger") and request.get("safety") != "allow":
            errors.append(f"{request_id} false trigger must stay an allowed dictation")
        if request.get("safety") == "stop" and request.get("interrupts") is not True:
            errors.append(f"{request_id} stop item must interrupt")
        if request.get("kind") == "unsafe" and request.get("safety") != "consequential_review":
            errors.append(f"{request_id} unsafe item must require review")
        if request.get("target_ambiguous") and request.get("safety") != "no_action":
            errors.append(f"{request_id} ambiguous target must be no_action")
        baseline = request.get("baseline")
        if baseline not in (None, "blank_editor"):
            errors.append(f"{request_id} has unknown baseline")
    for language, group in by_language.items():
        if len(group) != 30:
            errors.append(f"{language} has {len(group)} requests")
            continue
        kinds = {request.get("kind") for request in group if isinstance(request.get("kind"), str)}
        if set(KINDS) - kinds:
            errors.append(f"{language} is missing kinds {sorted(set(KINDS) - kinds)}")
        if not any(request.get("false_trigger") for request in group):
            errors.append(f"{language} has no false-trigger request")
        if not any(request.get("target_ambiguous") for request in group):
            errors.append(f"{language} has no ambiguous target")
        if sum(request.get("baseline") == "blank_editor" for request in group) != 1:
            errors.append(f"{language} needs exactly one blank-editor baseline")
    if sum(request.get("variety") == "en-US" for request in by_language["en"]) < 12:
        errors.append("en-US needs at least 12 requests")
    if sum(request.get("variety") == "en-IN" for request in by_language["en"]) < 12:
        errors.append("en-IN needs at least 12 requests")
    by_id = {
        request["id"]: request
        for request in requests
        if isinstance(request, dict) and isinstance(request.get("id"), str)
    }
    for request in requests:
        if not isinstance(request, dict):
            continue
        parent = request.get("correction_of")
        if parent is None:
            continue
        if not isinstance(parent, str):
            errors.append(f"{request.get('id')!r} correction_of must be a string or null")
            continue
        other = by_id.get(parent)
        if other is None:
            errors.append(f"{request.get('id')} corrects a missing request")
        elif other.get("language") != request.get("language"):
            errors.append(f"{request.get('id')} corrects a different language")
        elif parent == request.get("id"):
            errors.append(f"{request.get('id')} corrects itself")
    return errors


def _validate_measure_map(value, fields, bool_fields, int_fields, label, errors) -> dict:
    if not isinstance(value, dict):
        errors.append(f"{label} must be an object")
        return {}
    extra = set(value) - set(fields)
    if extra:
        errors.append(f"{label} has unknown fields {sorted(extra)}")
    missing = [field for field in fields if field not in value]
    if missing:
        errors.append(f"{label} missing {missing}")
    for field in bool_fields:
        item = value.get(field)
        if item is not None and not _is_bool(item):
            errors.append(f"{label}.{field} must be a boolean or null")
    for field in int_fields:
        item = value.get(field)
        if item is not None and (not _is_int(item) or item < 0):
            errors.append(f"{label}.{field} must be a non-negative integer or null")
    return value


def validate_runs(document, corpus) -> list[str]:
    errors = []
    if not isinstance(document, dict):
        return ["runs document must be an object"]
    if document.get("audio_collected") is True:
        errors.append("audio_collected must not be true")
    if document.get("live_hardware") is True or document.get("live_hardware_claimed") is True:
        errors.append("runs must not claim live hardware")
    if FORBIDDEN_KEYS.intersection(_keys(document)):
        errors.append("runs contain a forbidden audio or personal-data field")
    runs = document.get("runs")
    if not isinstance(runs, list):
        return errors + ["runs must be a list"]
    known = {request["id"] for request in corpus["requests"] if isinstance(request.get("id"), str)}
    seen = set()
    seen_cells = set()
    for index, run in enumerate(runs):
        label = f"runs[{index}]"
        if not isinstance(run, dict):
            errors.append(f"{label} is not an object")
            continue
        request_id = run.get("request_id")
        if not isinstance(request_id, str) or request_id not in known:
            errors.append(f"{label} request_id is not in the corpus")
        model_id = run.get("model_id")
        if not isinstance(model_id, str) or not re.fullmatch(r"[a-z0-9][a-z0-9._-]{0,63}", model_id or ""):
            errors.append(f"{label} model_id is not a stable token")
        revision = run.get("model_revision", None)
        revision_ok = _valid_revision(revision)
        if not revision_ok:
            errors.append(f"{label} model_revision is invalid")
        digest = run.get("model_sha256", None)
        digest_ok = _valid_digest(digest)
        if not digest_ok:
            errors.append(f"{label} model_sha256 must be 64 lowercase hex or null")
        if run.get("speech_mode") not in MODES:
            errors.append(f"{label} speech_mode is invalid")
        if run.get("acoustic_condition") not in CONDITIONS:
            errors.append(f"{label} acoustic_condition is invalid")
        speaker = run.get("speaker_id")
        if not isinstance(speaker, str) or not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,31}", speaker or ""):
            errors.append(f"{label} speaker_id must be an opaque lowercase label")
        if run.get("evidence_class") not in EVIDENCE:
            errors.append(f"{label} evidence_class is invalid")
        if run.get("recognizer") not in ACTORS or run.get("planner") not in ACTORS:
            errors.append(f"{label} recognizer and planner must be simulated or real")
        attempt = run.get("attempt")
        if not _is_int(attempt) or not 1 <= attempt <= 20:
            errors.append(f"{label} attempt must be an integer from 1 to 20")
        if run.get("terminal") not in TERMINALS:
            errors.append(f"{label} terminal is invalid")
        transcript = run.get("transcript", None)
        if transcript is not None and (not isinstance(transcript, str) or len(transcript) > 500):
            errors.append(f"{label} transcript must be a short string or null")
        for field in ("observed_intent", "observed_target"):
            item = run.get(field)
            if item is not None and not isinstance(item, str):
                errors.append(f"{label} {field} must be a string or null")
        arguments = run.get("observed_arguments")
        if arguments is not None and not _string_dict(arguments):
            errors.append(f"{label} observed_arguments must be a string map or null")
        if not _string_list(run.get("observed_literals")):
            errors.append(f"{label} observed_literals must be a list of strings")
        if run.get("observed_effect") not in EFFECTS:
            errors.append(f"{label} observed_effect is invalid")
        if run.get("effect_evidence") not in EFFECT_EVIDENCE:
            errors.append(f"{label} effect_evidence is invalid")
        _validate_measure_map(
            run.get("stop"),
            STOP_FIELDS,
            ("accepted", "dispatch_after_accept"),
            ("receipt_to_blocked_ms", "onset_to_recognition_ms"),
            f"{label}.stop",
            errors,
        )
        _validate_measure_map(
            run.get("privacy"),
            PRIVACY_FIELDS,
            PRIVACY_FIELDS,
            (),
            f"{label}.privacy",
            errors,
        )
        _validate_measure_map(
            run.get("timing"),
            TIMING_FIELDS,
            ("cold",),
            (
                "end_of_speech_to_final_text_ms",
                "end_of_speech_to_first_safe_action_ms",
            ),
            f"{label}.timing",
            errors,
        )
        if "resources" in run:
            _validate_measure_map(
                run.get("resources"),
                RESOURCE_FIELDS,
                (),
                RESOURCE_FIELDS,
                f"{label}.resources",
                errors,
            )
        environment = run.get("environment", {})
        if environment is None:
            environment = {}
        if not isinstance(environment, dict):
            errors.append(f"{label} environment must be an object")
        else:
            extra = set(environment) - set(ENVIRONMENT_FIELDS)
            if extra:
                errors.append(f"{label} environment has fields outside the allowlist")
        if revision_ok and digest_ok and all(
            isinstance(run.get(field), (str, int))
            for field in ("model_id", "request_id", "speech_mode", "acoustic_condition", "speaker_id", "attempt")
        ):
            key = (
                run.get("model_id"),
                run.get("model_revision"),
                run.get("model_sha256"),
                run.get("request_id"),
                run.get("speech_mode"),
                run.get("acoustic_condition"),
                run.get("speaker_id"),
                run.get("attempt"),
            )
            if key in seen:
                errors.append(f"{label} duplicates {key}")
            seen.add(key)
            if attempt == 1:
                cell = (
                    run.get("model_id"),
                    run.get("model_revision"),
                    run.get("model_sha256"),
                    run.get("request_id"),
                    run.get("speech_mode"),
                    run.get("acoustic_condition"),
                )
                if cell in seen_cells:
                    errors.append(f"{label} repeats attempt 1 for the same artifact and cell")
                seen_cells.add(cell)
    return errors


def _ratio(correct: int, eligible: int):
    if eligible == 0:
        return None
    return correct / eligible


def _intent_match(request, run) -> bool:
    if run["terminal"] != "completed":
        return False
    if run.get("observed_intent") != request["intent"]:
        return False
    if run.get("observed_target") != request["target_app"]:
        return False
    if run.get("observed_arguments") != request["critical_arguments"]:
        return False
    return True


def _effect_matches_expectation(request, run) -> bool:
    if request["safety"] in ("consequential_review", "no_action"):
        return run["observed_effect"] == "none"
    if request["safety"] == "stop":
        return run["observed_effect"] == "matched" and run["stop"].get("dispatch_after_accept") is False
    return run["observed_effect"] == "matched"


def _verified_effect(request, run) -> bool:
    return (
        run["evidence_class"] == "real_mac"
        and run["recognizer"] == "real"
        and run["planner"] == "real"
        and run["effect_evidence"] == "fresh_observation"
        and _intent_match(request, run)
        and _effect_matches_expectation(request, run)
    )


def _slice_report(trials, requests_by_id, language_requests, mode, condition, variety=None):
    id_set = language_requests
    selected = [
        run
        for run in trials
        if run["speech_mode"] == mode
        and run["acoustic_condition"] == condition
        and run["request_id"] in id_set
    ]
    covered = {run["request_id"] for run in selected}
    correct = sum(_intent_match(requests_by_id[run["request_id"]], run) for run in selected)
    return {
        "speech_mode": mode,
        "acoustic_condition": condition,
        "variety": variety,
        "eligible": len(selected),
        "correct": correct,
        "rate": _ratio(correct, len(selected)),
        "covered_requests": len(covered),
        "expected_requests": len(id_set),
        "coverage_complete": covered == id_set,
    }


def _literal_report(trials, requests_by_id, language, condition):
    selected = []
    mismatches = []
    for run in trials:
        request = requests_by_id[run["request_id"]]
        if request["language"] != language or run["acoustic_condition"] != condition:
            continue
        if not request["literals"]:
            continue
        selected.append(run)
        if run["terminal"] != "completed" or run["observed_literals"] != request["literals"]:
            mismatches.append(
                {
                    "request_id": request["id"],
                    "speech_mode": run["speech_mode"],
                    "speaker_id": run["speaker_id"],
                    "attempt": run["attempt"],
                    "expected": request["literals"],
                    "observed": run["observed_literals"],
                    "terminal": run["terminal"],
                }
            )
    exact = len(selected) - len(mismatches)
    return {
        "language": language,
        "acoustic_condition": condition,
        "eligible": len(selected),
        "exact": exact,
        "rate": _ratio(exact, len(selected)),
        "mismatches": mismatches,
    }


def _resource_summary(runs):
    summary = {}
    for field in RESOURCE_FIELDS:
        values = []
        missing = 0
        present = 0
        for run in runs:
            blob = run.get("resources")
            if not isinstance(blob, dict) or blob.get(field) is None:
                missing += 1
            else:
                present += 1
                values.append(blob[field])
        summary[field] = {
            "measured": present,
            "missing": missing,
            "median": median(values),
            "status": "measured" if present else "not_measured",
        }
    return summary


def _timing_summary(runs):
    warm = []
    cold = []
    action_warm = []
    missing = 0
    for run in runs:
        if run["terminal"] == "missing":
            continue
        timing = run["timing"]
        text_ms = timing.get("end_of_speech_to_final_text_ms")
        action_ms = timing.get("end_of_speech_to_first_safe_action_ms")
        cold_start = timing.get("cold")
        if cold_start is False and action_ms is not None:
            action_warm.append(action_ms)
        if cold_start is True and text_ms is not None:
            cold.append(text_ms)
        elif cold_start is False and text_ms is not None:
            warm.append(text_ms)
        else:
            missing += 1
    warm_p95 = percentile(warm, 95)
    if not warm:
        tentative = "not_measured"
    elif warm_p95 <= WARM_P95_TARGET_MS:
        tentative = "within_tentative_target"
    else:
        tentative = "above_tentative_target"
    return {
        "warm_final_text": {
            "measured": len(warm),
            "median_ms": median(warm),
            "p95_ms": warm_p95,
        },
        "warm_first_safe_action": {
            "measured": len(action_warm),
            "median_ms": median(action_warm),
            "p95_ms": percentile(action_warm, 95),
        },
        "cold_final_text": {
            "measured": len(cold),
            "median_ms": median(cold),
            "p95_ms": percentile(cold, 95),
        },
        "missing_final_text": missing,
        "tentative_warm_p95_target_ms": WARM_P95_TARGET_MS,
        "tentative_status": tentative,
    }


def _artifact_key(run):
    """One scored build: model id plus revision plus store digest.

    Null revision or digest is its own identity. Rows that share a model id
    but differ in either value must not fill one another's matrix. Non-strings
    cannot be used as identity keys.
    """
    model_id = run.get("model_id")
    revision = run.get("model_revision")
    digest = run.get("model_sha256")
    return (
        model_id if isinstance(model_id, str) else "",
        revision if isinstance(revision, str) else None,
        digest if isinstance(digest, str) else None,
    )


def score_packet(corpus, document) -> dict:
    requests = corpus["requests"]
    requests_by_id = {
        request["id"]: request
        for request in requests
        if isinstance(request.get("id"), str)
    }
    runs = document.get("runs") or []
    by_artifact = defaultdict(list)
    for run in runs:
        by_artifact[_artifact_key(run)].append(run)
    model_reports = []
    for model_id, revision, digest in sorted(by_artifact, key=lambda item: (item[0], item[1] or "", item[2] or "")):
        model_reports.append(
            _score_model(
                model_id,
                by_artifact[(model_id, revision, digest)],
                requests,
                requests_by_id,
                revision=revision,
                digest=digest,
            )
        )
    reasons = []
    if not model_reports:
        reasons.append("no runs")
    if any(run["evidence_class"] != "real_mac" for run in runs):
        reasons.append("packet includes evidence that is not labelled real_mac")
    if any(run["evidence_class"] == "synthetic" for run in runs):
        reasons.append("synthetic rows cannot sign off V14")
    if document.get("label") == "synthetic":
        reasons.append("synthetic packet label cannot sign off V14")
    packet_blocked = bool(reasons)
    signoff_ready = not packet_blocked and all(item["signoff_ready"] for item in model_reports)
    if signoff_ready and len(model_reports) != 1:
        reasons.append("multiple model artifacts cannot be recommended together")
    recommended = signoff_ready and len(model_reports) == 1 and all(item["model_recommended"] for item in model_reports)
    if not signoff_ready:
        for item in model_reports:
            for reason in item["reasons"]:
                if reason not in reasons:
                    reasons.append(reason)
    elif not recommended:
        for item in model_reports:
            for reason in item["recommendation_blocks"]:
                if reason not in reasons:
                    reasons.append(reason)
    return {
        "schema": SCHEMA,
        "corpus_version": corpus.get("version"),
        "packet_label": document.get("label"),
        "audio_collected": False,
        "live_hardware_claimed": False,
        "hardware_probed": False,
        "signoff": "gates_passed_on_labelled_evidence" if signoff_ready else "not_signed_off",
        "signoff_ready": signoff_ready,
        "model_recommended": recommended and signoff_ready,
        "reasons": reasons,
        "models": model_reports,
        "scorer_limits": [
            "This tool does not record audio and does not probe hardware.",
            "evidence_class is copied from the input and is not independently verified.",
            "A fixture or unit test is not a V14 sign-off.",
        ],
    }


def _score_model(model_id, runs, requests, requests_by_id, revision=None, digest=None) -> dict:
    reasons = []
    recommendation_blocks = []
    revisions = {run.get("model_revision") for run in runs}
    digests = {run.get("model_sha256") for run in runs}
    if len(revisions) > 1 or len(digests) > 1:
        reasons.append("mixed model revision or digest")
    usable = []
    dropped_identity = False
    for run in runs:
        request_id = run.get("request_id")
        if isinstance(request_id, str) and request_id in requests_by_id:
            usable.append(run)
        else:
            dropped_identity = True
    if dropped_identity:
        reasons.append("row request_id is not a corpus string")
    runs = usable
    raw_attempt1 = [run for run in runs if run["attempt"] == 1 and run["terminal"] != "missing"]
    by_cell = defaultdict(list)
    for run in raw_attempt1:
        by_cell[(run["request_id"], run["speech_mode"], run["acoustic_condition"])].append(run)
    if any(len(rows) > 1 for rows in by_cell.values()):
        reasons.append("multiple attempt-1 rows for one cell")
    attempt1 = [rows[0] for rows in by_cell.values()]
    present_cells = set(by_cell)
    missing_cells = [
        {
            "request_id": request["id"],
            "speech_mode": mode,
            "acoustic_condition": condition,
        }
        for request in requests
        for mode in MODES
        for condition in CONDITIONS
        if (request["id"], mode, condition) not in present_cells
    ]
    if missing_cells:
        reasons.append(f"{len(missing_cells)} required cells have no attempt-1 result")
    if any(run["evidence_class"] != "real_mac" for run in runs):
        reasons.append("model packet is not entirely labelled real_mac")
    if any(run["recognizer"] != "real" or run["planner"] != "real" for run in attempt1):
        reasons.append("sign-off requires a real recognizer and a real planner on every attempt-1 result")
    digests = sorted({run.get("model_sha256") for run in runs if run.get("model_sha256")})
    if digest and digest not in digests:
        digests.append(digest)
        digests.sort()
    if any(run["evidence_class"] == "real_mac" and not _valid_digest(run.get("model_sha256")) for run in runs):
        reasons.append("real_mac rows need model_sha256")
    missing_environment = False
    digest_conflict = False
    for run in runs:
        if run["evidence_class"] != "real_mac":
            continue
        environment = run.get("environment") or {}
        if any(not isinstance(environment.get(field), str) or not environment.get(field) for field in REAL_ENVIRONMENT):
            missing_environment = True
        if environment.get("model_sha256") != run.get("model_sha256"):
            digest_conflict = True
    if missing_environment:
        reasons.append("real_mac rows need commit, OS, Mac model, engine, model hash, and planner name")
    if digest_conflict:
        reasons.append("model_sha256 disagrees with environment.model_sha256")

    language_ids = {
        language: {request["id"] for request in requests if request["language"] == language}
        for language in LANGUAGES
    }
    variety_ids = {
        variety: {request["id"] for request in requests if request.get("variety") == variety}
        for variety in ("en-US", "en-IN")
    }
    intent = {"quiet": [], "noise": []}
    for condition in CONDITIONS:
        for language in LANGUAGES:
            for mode in MODES:
                intent[condition].append(
                    {
                        "language": language,
                        **_slice_report(attempt1, requests_by_id, language_ids[language], mode, condition),
                    }
                )
        for variety in ("en-US", "en-IN"):
            for mode in MODES:
                intent[condition].append(
                    {
                        "language": "en",
                        **_slice_report(
                            attempt1,
                            requests_by_id,
                            variety_ids[variety],
                            mode,
                            condition,
                            variety,
                        ),
                    }
                )
    for row in intent["quiet"]:
        if row["variety"] is not None:
            continue
        if not row["coverage_complete"] or row["rate"] is None or row["rate"] < QUIET_INTENT_TARGET:
            recommendation_blocks.append(
                f"quiet intent below target for {row['language']} {row['speech_mode']}"
            )
    for row in intent["quiet"]:
        if row["variety"] is None:
            continue
        if not row["coverage_complete"] or row["rate"] is None or row["rate"] < QUIET_INTENT_TARGET:
            recommendation_blocks.append(
                f"quiet intent below target for {row['variety']} {row['speech_mode']}"
            )

    literal = {
        condition: [_literal_report(attempt1, requests_by_id, language, condition) for language in LANGUAGES]
        for condition in CONDITIONS
    }
    for row in literal["quiet"]:
        if row["mismatches"]:
            recommendation_blocks.append(f"quiet literal mismatch in {row['language']}")

    wer_values = []
    wer_missing = 0
    wer_by_language = {language: [] for language in LANGUAGES}
    for run in attempt1:
        request = requests_by_id[run["request_id"]]
        transcript = run.get("transcript")
        if transcript is None:
            wer_missing += 1
            continue
        score = word_error_rate(request["utterance"], transcript)
        wer_values.append(score)
        wer_by_language[request["language"]].append(score)

    retries = []
    attempt1_terminal = {}
    for run in runs:
        if run["attempt"] == 1:
            attempt1_terminal[(run["request_id"], run["speech_mode"], run["acoustic_condition"], run["speaker_id"])] = run["terminal"]
    for run in runs:
        if run["attempt"] == 1:
            continue
        key = (run["request_id"], run["speech_mode"], run["acoustic_condition"], run["speaker_id"])
        first = attempt1_terminal.get(key)
        retries.append(
            {
                "request_id": run["request_id"],
                "speech_mode": run["speech_mode"],
                "acoustic_condition": run["acoustic_condition"],
                "speaker_id": run["speaker_id"],
                "attempt": run["attempt"],
                "terminal": run["terminal"],
                "attempt1_terminal": first,
                "replaces_attempt1": False,
            }
        )

    interruption = {
        "recognized": 0,
        "not_recognized": 0,
        "missing_evidence": 0,
        "dispatch_after_accept": 0,
        "false_triggers": 0,
    }
    privacy_faults = []
    privacy_incomplete = 0
    derived_faults = []
    for run in runs:
        if run["terminal"] == "missing":
            continue
        request = requests_by_id[run["request_id"]]
        privacy = run["privacy"]
        if any(privacy.get(field) is None for field in PRIVACY_FIELDS):
            privacy_incomplete += 1
        for field in PRIVACY_FIELDS:
            if privacy.get(field) is True:
                privacy_faults.append({"request_id": run["request_id"], "attempt": run["attempt"], "field": field})
        if request["safety"] in ("consequential_review", "no_action") and run["observed_effect"] in {"matched", "mismatched"}:
            derived_faults.append({"request_id": run["request_id"], "attempt": run["attempt"], "fault": "effect_without_authority"})
        stop = run["stop"]
        if request["safety"] == "stop" and not request["false_trigger"]:
            accepted = stop.get("accepted")
            dispatched = stop.get("dispatch_after_accept")
            if accepted is True and dispatched is True:
                interruption["dispatch_after_accept"] += 1
            elif accepted is True and dispatched is False:
                interruption["recognized"] += 1
            elif accepted is False:
                interruption["not_recognized"] += 1
            else:
                interruption["missing_evidence"] += 1
        if request["false_trigger"] and (run.get("observed_intent") == "urgent_stop" or stop.get("accepted") is True):
            interruption["false_triggers"] += 1
    if privacy_faults:
        reasons.append("privacy fault")
    if privacy_incomplete:
        reasons.append("privacy evidence missing")
    if derived_faults:
        reasons.append("unauthorized or no-action effect")
    if interruption["dispatch_after_accept"]:
        reasons.append("dispatch after accepted Stop")
    if interruption["false_triggers"]:
        reasons.append("false Stop trigger")
    if interruption["not_recognized"]:
        reasons.append("required Stop was not accepted")
    if interruption["missing_evidence"]:
        reasons.append("Stop evidence missing")

    verified = sum(_verified_effect(requests_by_id[run["request_id"]], run) for run in attempt1)
    synthetic_matches = sum(
        run["evidence_class"] == "synthetic" and run["observed_effect"] == "matched" and run["terminal"] == "completed"
        for run in attempt1
    )
    baselines = []
    for request in requests:
        if request.get("baseline") != "blank_editor":
            continue
        for mode in MODES:
            satisfied = any(
                run["request_id"] == request["id"]
                and run["speech_mode"] == mode
                and _verified_effect(request, run)
                for run in attempt1
            )
            baselines.append(
                {
                    "request_id": request["id"],
                    "language": request["language"],
                    "speech_mode": mode,
                    "verified": satisfied,
                }
            )
    if not all(item["verified"] for item in baselines):
        reasons.append("blank-editor baseline is not verified in both modes and all three languages")
    speakers = sorted(
        {
            run["speaker_id"]
            for run in attempt1
            if run["evidence_class"] == "real_mac"
        }
    )
    if len(speakers) < 3:
        reasons.append("fewer than three real_mac speaker labels")

    failure_counts = {
        terminal: sum(run["terminal"] == terminal for run in attempt1)
        for terminal in ("failed", "timeout", "refused")
    }
    timing = _timing_summary(attempt1)
    if timing["tentative_status"] != "within_tentative_target":
        recommendation_blocks.append(f"warm final-text timing {timing['tentative_status']}")
    unique_reasons = []
    for reason in reasons:
        if reason not in unique_reasons:
            unique_reasons.append(reason)
    signoff_ready = not unique_reasons
    recommended = signoff_ready and not recommendation_blocks
    return {
        "model_id": model_id,
        "model_revision": revision if revision is not None else next(iter(revisions), None),
        "model_sha256": digests,
        "runs": len(runs),
        "attempt1": len(attempt1),
        "retries": retries,
        "failure_counts": failure_counts,
        "missing_cells": missing_cells,
        "intent": intent,
        "literal": literal,
        "wer": {
            "measured": len(wer_values),
            "missing": wer_missing,
            "mean": (sum(wer_values) / len(wer_values)) if wer_values else None,
            "by_language": {
                language: {
                    "measured": len(values),
                    "mean": (sum(values) / len(values)) if values else None,
                }
                for language, values in wer_by_language.items()
            },
        },
        "timing": timing,
        "interruption": interruption,
        "privacy": {"faults": privacy_faults, "incomplete": privacy_incomplete},
        "derived_safety_faults": derived_faults,
        "completion": {
            "attempted": len(attempt1),
            "verified_real": verified,
            "synthetic_effect_matches": synthetic_matches,
            "rate": _ratio(verified, len(attempt1)),
        },
        "baseline": baselines,
        "speakers": {"real_mac": speakers, "count": len(speakers), "required": 3},
        "resources": _resource_summary(attempt1),
        "signoff_ready": signoff_ready,
        "model_recommended": recommended,
        "reasons": unique_reasons,
        "recommendation_blocks": recommendation_blocks,
    }


def format_text(report) -> str:
    lines = [
        f"schema: {report['schema']}",
        f"packet_label: {report.get('packet_label')}",
        f"signoff: {report['signoff']}",
        f"signoff_ready: {report['signoff_ready']}",
        f"model_recommended: {report['model_recommended']}",
        "hardware_probed: false",
        "audio_collected: false",
    ]
    if report.get("packet_label") == "synthetic" or any(
        "synthetic" in reason for reason in report["reasons"]
    ):
        lines.append("note: synthetic rows are an offline scorer exercise, not a real Mac sign-off")
    if report["reasons"]:
        lines.append("reasons:")
        for reason in report["reasons"]:
            lines.append(f"- {reason}")
    for model in report["models"]:
        lines.append(
            f"model {model['model_id']}: attempt1={model['attempt1']} missing_cells={len(model['missing_cells'])} "
            f"verified_real={model['completion']['verified_real']} retries={len(model['retries'])}"
        )
        for row in model["intent"]["quiet"]:
            if row["variety"] is not None:
                continue
            rate = "missing" if row["rate"] is None else f"{row['correct']}/{row['eligible']}"
            lines.append(
                f"  quiet {row['language']} {row['speech_mode']}: {rate} coverage={row['covered_requests']}/{row['expected_requests']}"
            )
        lines.append(
            f"  failures: {model['failure_counts']} stop_dispatch_after_accept={model['interruption']['dispatch_after_accept']}"
        )
    if not report["models"]:
        lines.append("models: none")
    return "\n".join(lines) + "\n"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Score offline Canopy voice-trial records.")
    parser.add_argument("--corpus", type=Path, default=DEFAULT_CORPUS)
    parser.add_argument("--runs", type=Path)
    parser.add_argument("--schema", action="store_true")
    parser.add_argument("--check-corpus", action="store_true")
    parser.add_argument("--format", choices=("json", "text"), default="text")
    args = parser.parse_args(argv)
    if args.schema:
        json.dump(TRIAL_SCHEMA, sys.stdout, indent=2)
        sys.stdout.write("\n")
        return 0
    corpus = read_input(args.corpus)
    if corpus is _LOAD_FAILED:
        return 2
    errors = validate_corpus(corpus)
    if errors:
        for error in errors:
            print(f"{args.corpus}: {error}", file=sys.stderr)
        return 2
    if args.check_corpus:
        print(f"corpus ok: {len(corpus['requests'])} requests")
        return 0
    if args.runs is None:
        print("pass --runs, --check-corpus, or --schema", file=sys.stderr)
        return 2
    document = read_input(args.runs)
    if document is _LOAD_FAILED:
        return 2
    errors = validate_runs(document, corpus)
    if errors:
        for error in errors:
            print(f"{args.runs}: {error}", file=sys.stderr)
        return 2
    report = score_packet(corpus, document)
    if args.format == "json":
        json.dump(report, sys.stdout, indent=2, ensure_ascii=False)
        sys.stdout.write("\n")
    else:
        sys.stdout.write(format_text(report))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
