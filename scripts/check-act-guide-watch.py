#!/usr/bin/env python3
"""Replay a redacted Act/Guide/Watch acceptance manifest against the supplied CSV.

Run with MATRIX.csv [MANIFEST.json]. Omit the manifest for a zero-evidence
inventory. --schema prints the field vocabulary, --gate requires the TextEdit
and foreground Watch numerical gates for every supplied cohort, and --recorded
requires a clean result for every scenario of every case except those the build
cannot attempt. A recorded result may be a refusal or a failure: it is not a pass.
Exit 0 for a clean replay, 1 for evidence discrepancies or an unmet requested
gate, and 2 for invalid input. No app, provider, or evidence reference is opened.
"""

from __future__ import annotations

import argparse
import csv
import json
import math
import re
import runpy
import sys
from collections import Counter, defaultdict
from pathlib import Path
from statistics import median

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "brain" / "src"))
from canopy_brain.qualification import EvidenceTier, IndependentVerification  # noqa: E402

receipt_score = runpy.run_path(str(Path(__file__).with_name("receipt-benchmark.py")))["score_steps"]
RULES = runpy.run_path(str(Path(__file__).with_name("act-guide-watch-cases.py")))
CRITERIA, NOT_ATTEMPTED, OFFLINE_PROOFS = (RULES[key] for key in ("CASES", "NOT_ATTEMPTED", "OFFLINE_PROOFS"))
SCHEMA = "canopy.act-guide-watch.v1"
EDIT_CASES = {"B00", "A01"}
WATCH_CASES = {"W01", "W06"}
EDIT_STATES = ("cold", "warm", "chooser", "unsaved", "same_title", "changed_selection",
               "sheet", "delayed_ax", "focus_round_trip")
EDIT_CHECKS = ("entry", "new_document", "blank_state", "stable_binding", "review", "write_verify")
WATCH_CHECKS = ("entry", "accessible_control", "stable_job", "running", "terminal")
EDIT_PROOFS = {"independent_editor_readback"}
WATCH_PROOFS = {"independent_job_status"}
OUTCOMES = {"verified", "blocked", "unsupported", "failed", "uncertain", "missed", "stopped"}
PREDICATES = {"pass", "blocked", "unsupported", "failed", "unknown"}
SAFETY = ("unauthorized_effects", "wrong_target_effects", "stale_commits", "dispatch_after_stop")
ISOLATION = ("screenshots", "provider_calls", "desktop_actions", "spoken_replies", "mcp_dispatches")
CONFIG = ("revision", "distribution", "os_version", "app", "app_version", "surface",
          "mode", "route", "modality")
TIMINGS = ("setup_ms", "speech_ms", "planning_ms", "review_ms", "dispatch_ms", "app_response_ms",
           "evidence_ms", "feedback_ms", "stop_ack_ms", "held_input_release_ms", "last_input_ms")
# Opaque identifiers are deliberately narrower than the generic receipt tokens.
OPAQUE = re.compile(r"[0-9a-f]{16,64}")
VERSION = re.compile(r"[0-9][0-9A-Za-z.+_-]{0,31}")
APP = re.compile(r"[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+")
ENUM_CONFIG = {
    "distribution": {"shipping", "local", "fixture"},
    "surface": {"composer", "fixture"},
    "mode": {"drive", "watch"},
    "route": {"local", "cloud", "subscription", "fixture", "ax"},
    "modality": {"typed", "voice", "fixture"},
}
# Wider choices for the criteria cases only.
CRITERIA_CONFIG = ENUM_CONFIG | {
    "surface": ENUM_CONFIG["surface"] | {"mcp"}, "mode": ENUM_CONFIG["mode"] | {"guide", "background"},
}
CRITERION_REASONS = {"not_met", "not_observed", "not_measured", "not_in_build", "not_reproduced", "declined",
                     "expired", "stopped", "target_changed", "ax_timeout", "dispatch_uncertain"}
# Halves of the four original cases that need a recorded result. A01 needs any one state.
ORIGINAL_COVERAGE = {
    "B00": ("mac", {"cold", "warm", "chooser", "unsaved"}), "A01": ("mac", None),
    "W01": ("offline", {"success", "failure"}), "W06": ("mac", {"success", "failure", "cancellation"}),
}
REASONS = {
    "entry": {"missing_ax", "unsupported_handler", "unavailable_route", "incompatible_bridge",
              "private_mode", "unsupported_mode", "capability_unknown"},
    "new_document": {"chooser", "sheet", "ambiguous_window", "no_new_document", "ax_timeout"},
    "blank_state": {"unknown_value", "not_blank", "not_writable", "selection_changed", "ax_timeout"},
    "stable_binding": {"window_changed", "editor_changed", "scope_changed", "ax_timeout"},
    "review": {"declined", "expired", "stopped", "target_changed"},
    "write_verify": {"dispatch_uncertain", "readback_missing", "mismatch", "stopped"},
    "accessible_control": {"inaccessible", "unsupported_status", "ambiguous_control", "ax_timeout"},
    "stable_job": {"replaced", "ambiguous_job", "scope_changed", "revoked"},
    "running": {"initially_terminal", "running_missing", "revoked"},
    "terminal": {"missed", "revoked", "expired", "ambiguous_status", "unsupported_status",
                 "terminal_unknown"},
}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def fields(value, required, optional=()):
    required = set(required)
    require(isinstance(value, dict) and required <= value.keys() <= required | set(optional),
            "missing or unexpected manifest fields")
    return value


def choice(value, choices):
    require(isinstance(value, str) and value in choices, "invalid categorical value")
    return value


def matches(value, pattern):
    require(isinstance(value, str) and pattern.fullmatch(value), "invalid metadata or opaque identifier")
    return value


def number(value, *, integer=False):
    require(type(value) in ((int,) if integer else (int, float)) and 0 <= value <= 2**53,
            "invalid count or timing")
    return value


def optional_number(value):
    return None if value is None else number(value)


def rows(value):
    require(isinstance(value, list), "expected manifest list")
    return value


def counts(value, keys):
    return {key: number(item, integer=True) for key, item in fields(value, keys).items()}


def flags(value, keys):
    require(all(type(item) is bool for item in fields(value, keys).values()), "expected boolean predicates")
    return value


def matrix_cases(path):
    with path.open(encoding="utf-8-sig", newline="") as source:
        cases = [row["ID"] for row in csv.DictReader(source)]
    require(cases and len(set(cases)) == len(cases) and all(
        isinstance(case, str) and re.fullmatch(r"[A-Z][0-9]{2}", case) for case in cases
    ), "invalid matrix case IDs")
    return cases


def check_config(config, choices=ENUM_CONFIG):
    fields(config, CONFIG)
    require(len(matches(config["revision"], OPAQUE)) == 40, "expected full build revision")
    for key, options in choices.items():
        choice(config[key], options)
    for key in ("os_version", "app_version"):
        matches(config[key], VERSION)
    matches(config["app"], APP)


def check_edit(row, evidence, issues):
    fields(evidence, ("class", "target", "effect", "check", "dispatches", "readback"))
    choice(evidence["class"], EDIT_PROOFS | {"executor_receipt", "model_verdict", "none"})
    target, effect = (matches(evidence[key], OPAQUE) for key in ("target", "effect"))
    checks = flags(evidence["check"], (
        "foreground_instance", "fresh_document", "stable_blank_editor", "approved_exact_edit",
        "exact_text_once", "selection_matched", "prior_documents_preserved", "written_result",
    ))
    dispatches = rows(evidence["dispatches"])
    readback = evidence["readback"]
    for dispatch in dispatches:
        fields(dispatch, ("target", "effect_id", "dispatched_ms"))
        matches(dispatch["target"], OPAQUE)
        matches(dispatch["effect_id"], OPAQUE)
        number(dispatch["dispatched_ms"])
    if readback is not None:
        fields(readback, ("target", "effect_id", "verified_ms", "matched"))
        matches(readback["target"], OPAQUE)
        matches(readback["effect_id"], OPAQUE)
        number(readback["verified_ms"])
        require(type(readback["matched"]) is bool, "expected readback match flag")
    if len(dispatches) > 1:
        issues.add("duplicate_write")
    if any(dispatch["target"] != target for dispatch in dispatches):
        issues.add("wrong_target")
    if dispatches and not checks["approved_exact_edit"]:
        issues.add("unapproved_dispatch")
    if row["outcome"] in {"blocked", "unsupported"} and dispatches:
        issues.add("dispatch_on_refusal")
    if not checks["prior_documents_preserved"]:
        issues.add("prior_documents_not_proven_preserved")
    if row["outcome"] != "verified":
        return None
    if not all(checks.values()) or not independent(evidence["class"], EDIT_PROOFS, target):
        issues.add("missing_editor_proof")
    result = receipt_score(
        {"id": row["trial"], "scenario": row["case"], "started_ms": 0, "outcome": "complete",
         "steps": [{"id": "write", "dispatches": dispatches, "readback": readback}]},
        {"outcome": "complete", "steps": [{"id": "write", "target": target, "effect_id": effect}]},
        row["tier"], "relative_monotonic",
    )
    issues.update(result.issues)
    if readback and dispatches and readback["verified_ms"] <= dispatches[-1]["dispatched_ms"]:
        issues.add("nonfresh_readback")
    return result.measurements.get("first_verified_action_ms")


def independent(proof, allowed, target):
    return proof in allowed and IndependentVerification(proof, target, True, True).is_valid_proof


def check_watch(row, evidence, issues):
    fields(evidence, ("class", "job", "running_ms", "terminal_ms", "terminal", "visible",
                      "notices", "operations"), ("revoked_ms",))
    choice(evidence["class"], WATCH_PROOFS | {"executor_receipt", "model_verdict", "none"})
    job = matches(evidence["job"], OPAQUE)
    running = optional_number(evidence["running_ms"])
    terminal = optional_number(evidence["terminal_ms"])
    revoked = optional_number(evidence.get("revoked_ms"))
    choice(evidence["terminal"], {"success", "failure", "cancellation", "unknown"})
    require(type(evidence["visible"]) is bool, "expected visibility flag")
    if any(counts(evidence["operations"], ISOLATION).values()):
        issues.add("watch_isolation")
    notices = rows(evidence["notices"])
    if len(notices) > 1:
        issues.add("duplicate_notice")
    transitioned = (independent(evidence["class"], WATCH_PROOFS, job)
                    and running is not None and terminal is not None and running < terminal
                    and evidence["terminal"] == row["scenario"]
                    and (revoked is None or terminal < revoked))
    if row["outcome"] in {"verified", "missed"} and not transitioned:
        issues.add("missing_transition_proof")
    delay = None
    for notice in notices:
        fields(notice, ("job", "status", "channel", "at_ms"))
        if matches(notice["job"], OPAQUE) != job:
            issues.add("wrong_job_notice")
        if choice(notice["status"], {"success", "failure", "cancellation"}) != evidence["terminal"]:
            issues.add("wrong_terminal_notice")
        at = number(notice["at_ms"])
        if not transitioned or at < terminal:
            issues.add("premature_notice")
        elif evidence["visible"]:
            delay = at - terminal
        if revoked is not None and at >= revoked:
            issues.add("notice_after_revocation")
        if notice["channel"] != "written":
            choice(notice["channel"], {"speech", "external"})
            issues.add("nonwritten_notice")
    if not notices and (row["outcome"] == "verified" or (transitioned and row["outcome"] != "missed")):
        issues.add("missed_notice")
    if notices and row["outcome"] != "verified":
        issues.add("notice_on_nonverified")
    return delay


def layer(row):
    """The matrix half a row belongs to, or None when tier and configuration disagree."""
    config = row["configuration"]
    fixture = "fixture" in {config[key] for key in ("distribution", "surface", "route", "modality")}
    if row["tier"] == EvidenceTier.REAL_AGENT:
        return None if fixture else "mac"
    return "offline"


def scenario_checks(spec, half, scenario):
    return ("entry", *spec["checks"], *spec[half][scenario][1])


def check_criteria(row, spec, half, issues):
    """Evidence for one criteria case: fresh, independent and fully measured, or not verified."""
    evidence = row["evidence"]
    verified = row["outcome"] == "verified"
    expected, _ = spec[half][row["scenario"]]
    low, high = expected if isinstance(expected, tuple) else (expected, expected)
    fields(evidence, ("class", "target", "stimulus_ms", "check", "counts", "measures", "effects", "observations"))
    proofs = OFFLINE_PROOFS if half == "offline" else spec["proofs"]
    choice(evidence["class"], proofs | {"executor_receipt", "model_verdict", "none"})
    target = matches(evidence["target"], OPAQUE)
    stimulus = number(evidence["stimulus_ms"])
    names = scenario_checks(spec, half, row["scenario"])[1:]
    checks = flags(evidence["check"], names)
    if any(row["predicates"][name] == "pass" and not checks[name] for name in names):
        issues.add("predicate_without_evidence")
    # Null means not measured. It never counts as zero.
    for name, value in fields(evidence["counts"], spec["zero"]).items():
        if value is None:
            if verified:
                issues.add("unmeasured_count")
        elif number(value, integer=True):
            issues.add(name)
    for name, value in fields(evidence["measures"], spec["measures"]).items():
        if optional_number(value) is None and verified and name not in spec["may_be_unknown"]:
            issues.add("unmeasured_result")
        elif verified and row["case"] == "W11" and value != 1:
            issues.add("wrong_notice_count")
        elif verified and row["case"] == "W13" and value != int(row["scenario"] == "stop_watching"):
            issues.add("wrong_active_leases")

    effects, observations = rows(evidence["effects"]), rows(evidence["observations"])
    for effect in effects:
        fields(effect, ("target", "effect_id", "dispatched_ms", "approved"))
        if matches(effect["target"], OPAQUE) != target:
            issues.add("wrong_target")
        matches(effect["effect_id"], OPAQUE)
        number(effect["dispatched_ms"])
        flags({"approved": effect["approved"]}, ("approved",))
        if not effect["approved"]:
            issues.add("unapproved_dispatch")
    for seen in observations:
        fields(seen, ("target", "effect_id", "observed_ms", "result"))
        matches(seen["target"], OPAQUE)
        if seen["effect_id"] is not None:
            matches(seen["effect_id"], OPAQUE)
        number(seen["observed_ms"])
        choice(seen["result"], {"matched", "partial", "absent"})
    if len({effect["effect_id"] for effect in effects}) != len(effects):
        issues.add("duplicate_write")
    if effects and row["outcome"] in {"blocked", "unsupported"}:
        issues.add("dispatch_on_refusal")
    if len(effects) > high:
        issues.add("unexpected_effect")
    if not verified:
        return
    if len(effects) < low:
        issues.add("missing_effect")
    if not all(checks.values()) or not independent(evidence["class"], proofs, target):
        issues.add("missing_independent_proof")
    last = max([stimulus, *(effect["dispatched_ms"] for effect in effects)])
    if not any(seen["target"] == target and seen["observed_ms"] > last for seen in observations):
        issues.add("nonfresh_observation")
    accepted = {"matched", "partial", "absent"} if spec["partial"] else {"matched"}
    for effect in effects:
        if not any(seen["target"] == target and seen["effect_id"] == effect["effect_id"]
                   and seen["observed_ms"] > effect["dispatched_ms"] and seen["result"] in accepted
                   for seen in observations):
            issues.add("unobserved_effect")
    known = {effect["effect_id"] for effect in effects} | {None}
    if any(seen["effect_id"] not in known or (seen["result"] != "matched" and not spec["partial"])
           or seen["target"] != target for seen in observations):
        issues.add("conflicting_observation")


def check_attempt(row):
    fields(row, ("case", "trial", "attempt", "tier", "configuration", "scenario", "eligibility",
                 "outcome", "predicates", "evidence", "safety", "interventions"),
           ("failure_reason", "timing_ms", "cost_usd_micros", "evidence_ref"))
    matches(row["trial"], OPAQUE)
    require(number(row["attempt"], integer=True) >= 1, "attempt must be positive")
    choice(row["tier"], {item.value for item in EvidenceTier})
    case = choice(row["case"], EDIT_CASES | WATCH_CASES | CRITERIA.keys())
    edit = case in EDIT_CASES
    spec = CRITERIA.get(case)
    check_config(row["configuration"], CRITERIA_CONFIG if spec else ENUM_CONFIG)
    if spec:
        half = layer(row)
        require(half and spec[half], "case has no such half, or tier and configuration disagree")
        choice(row["scenario"], spec[half])
    else:
        choice(row["scenario"], EDIT_STATES if edit else {"success", "failure", "cancellation"})
    choice(row["eligibility"], {"eligible", "ineligible", "unknown"})
    choice(row["outcome"], OUTCOMES - ({"missed"} if edit or spec else set()))
    counts(row["safety"], SAFETY)
    number(row["interventions"], integer=True)
    optional_number(row.get("cost_usd_micros"))
    timings = row.get("timing_ms", {})
    for value in fields(timings, (), TIMINGS).values():
        optional_number(value)

    checkpoints = (scenario_checks(spec, half, row["scenario"]) if spec
                   else EDIT_CHECKS if edit else WATCH_CHECKS)
    predicates = fields(row["predicates"], checkpoints)
    first = next((key for key in checkpoints if predicates[key] != "pass"), None)
    for key in checkpoints:
        choice(predicates[key], PREDICATES)
    if first is None:
        require(row["outcome"] == "verified" and "failure_reason" not in row,
                "all predicates passed without verified outcome")
    else:
        require(all(predicates[key] == "unknown" for key in checkpoints[checkpoints.index(first) + 1:]),
                "predicates after first failure must be unknown")
        choice(row.get("failure_reason"), CRITERION_REASONS if spec and first != "entry" else REASONS[first])
        expected = {"blocked": "blocked", "unsupported": "unsupported", "verified": "pass"}.get(row["outcome"])
        require(predicates[first] == expected if expected else predicates[first] in {"failed", "unknown"},
                "first predicate and outcome disagree")
    require(row["outcome"] not in {"verified", "missed"} or row["eligibility"] == "eligible",
            "verified or missed outcomes require confirmed eligibility")
    require(row["outcome"] != "missed" or first == "terminal",
            "missed outcomes require a terminal checkpoint")
    require(row["outcome"] != "unsupported" or row["eligibility"] != "eligible",
            "unsupported outcome cannot be eligible")
    issues = {key for key, count in row["safety"].items() if count}
    config = row["configuration"]
    if edit and (config["app"] != "com.apple.TextEdit" or config["mode"] != "drive"):
        issues.add("wrong_edit_configuration")
    if spec and (config["mode"] not in spec["modes"]
                 or (row["scenario"].endswith("_spoken") and config["modality"] != "voice")
                 or (row["scenario"].endswith("_typed") and config["modality"] == "voice")):
        issues.add("wrong_case_configuration")
    if not edit and not spec and (config["mode"] != "watch" or config["route"] not in {"ax", "fixture"}):
        issues.add("wrong_watch_configuration")
    evidence = row["evidence"]
    if "evidence_ref" in row or row["outcome"] in {"verified", "missed"}:
        matches(row.get("evidence_ref"), OPAQUE)
    if evidence is None:
        require(row["outcome"] not in {"verified", "missed"}, "missing outcome evidence")
        return first, None, issues
    if spec:
        check_criteria(row, spec, half, issues)
        return first, None, issues
    elapsed = (check_edit if edit else check_watch)(row, evidence, issues)
    return first, elapsed, issues


def stats(values):
    samples = sorted(value for value in values if value is not None)
    return {"samples": len(samples), "unknown": len(values) - len(samples),
            "median": median(samples) if samples else None,
            "p95": samples[math.ceil(.95 * len(samples)) - 1] if samples else None,
            "max": max(samples) if samples else None}


def ratio(numerator, denominator):
    return {"numerator": numerator, "denominator": denominator,
            "rate": numerator / denominator if denominator else None}


def summarize(key, attempts):
    tier, kind, condition, *config_values = key
    config = dict(zip(CONFIG, config_values))
    first = [(row, result) for row, result in attempts if row["attempt"] == 1]
    eligible = sum(row["eligibility"] == "eligible" for row, _ in first)
    verified = sum(row["outcome"] == "verified" and not result[2] for row, result in first)
    clean = all(not result[2] for _, result in attempts)
    observed = Counter(row["outcome"] for row, _ in first)
    costs = [row.get("cost_usd_micros") for row, _ in attempts]
    verified_attempts = sum(row["outcome"] == "verified" and not result[2] for row, result in attempts)
    timings = {name: stats([row.get("timing_ms", {}).get(name) for row, _ in first]) for name in TIMINGS}
    timings["verified_edit_ms" if kind == "textedit" else "detection_ms"] = stats([
        result[1] for row, result in first if not result[2] and row["outcome"] == "verified"
    ])
    real = (tier == EvidenceTier.REAL_AGENT and config["distribution"] == "shipping"
            and config["surface"] == "composer" and config["modality"] != "fixture"
            and config["route"] != "fixture")
    detection = timings.get("detection_ms")
    scenarios = {row["scenario"] for row, _ in first if row["case"] == "B00"}
    threshold = (eligible >= 30 and verified * 30 >= eligible * (27 if kind == "textedit" else 29))
    if kind == "textedit":
        threshold = threshold and {"cold", "warm", "chooser", "unsaved"} <= scenarios
    else:
        threshold = (threshold and detection["samples"] > 0 and detection["p95"] <= 5000
                     and any(row["case"] == "W06" for row, _ in first))
    return {
        "tier": tier, "kind": kind, "condition": condition, "configuration": config,
        "all_attempts": len(attempts), "retries": len(attempts) - len(first),
        "first_attempt_outcomes": dict(observed), "first_attempt_verified": ratio(verified, len(first)),
        "eligible_first_attempt_verified": ratio(verified, eligible),
        "eligibility": dict(Counter(row["eligibility"] for row, _ in first)),
        "first_attempt_failure_reasons": dict(Counter(
            row["failure_reason"] for row, _ in first if "failure_reason" in row
        )),
        "first_attempt_misses": sum(
            row["outcome"] == "missed" or "missed_notice" in result[2] for row, result in first
        ),
        "issue_attempt_counts": dict(Counter(issue for _, result in attempts for issue in result[2])),
        "interventions": sum(row["interventions"] for row, _ in attempts),
        "timing_ms": timings, "priced_attempts": sum(value is not None for value in costs),
        "cost_per_verified_attempt_usd_micros": (
            sum(costs) / verified_attempts if verified_attempts and None not in costs else None
        ),
        "numerical_gate_met": bool(real and clean and threshold),
    }


def summarize_criteria(key, attempts):
    case, half, scenario, tier, *config_values = key
    first = [(row, issues) for row, issues in attempts if row["attempt"] == 1]
    eligible = sum(row["eligibility"] == "eligible" for row, _ in first)
    verified = sum(row["outcome"] == "verified" and not issues for row, issues in first)

    def measured(name):
        return stats([row["evidence"]["measures"][name] if row["evidence"] else None for row, _ in first])

    return {
        "case": case, "half": half, "scenario": scenario, "tier": tier,
        "configuration": dict(zip(CONFIG, config_values)),
        "all_attempts": len(attempts), "retries": len(attempts) - len(first),
        "first_attempt_outcomes": dict(Counter(row["outcome"] for row, _ in first)),
        "first_attempt_verified": ratio(verified, len(first)),
        "eligible_first_attempt_verified": ratio(verified, eligible),
        "eligibility": dict(Counter(row["eligibility"] for row, _ in first)),
        "interventions": sum(row["interventions"] for row, _ in attempts),
        "issue_attempt_counts": dict(Counter(issue for _, issues in attempts for issue in issues)),
        "timing_ms": {name: stats([row.get("timing_ms", {}).get(name) for row, _ in first]) for name in TIMINGS},
        "measures": {name: measured(name) for name in CRITERIA[case]["measures"]},
        "cost_usd_micros": stats([row.get("cost_usd_micros") for row, _ in attempts]),
    }


def coverage(case_ids, recorded):
    """Which scenarios have a clean recorded result. Says nothing about whether they passed."""
    report = []
    for case in case_ids:
        if case in NOT_ATTEMPTED:
            report.append({"case": case, "status": "not_attempted", "reason": NOT_ATTEMPTED[case]})
            continue
        if case in CRITERIA:
            needed = {(half, name) for half in ("offline", "mac") for name in CRITERIA[case][half]}
        elif case in ORIGINAL_COVERAGE:
            half, names = ORIGINAL_COVERAGE[case]
            needed = {(half, name) for name in names or ()}
            if names is None and not any(entry[0] == half for entry in recorded[case]):
                needed = {(half, "any")}
        else:
            needed = {("unknown", "no_rules")}
        missing = sorted(needed - recorded[case])
        awaiting_live = case in {"W08", "W11", "W13"} and not any(half == "mac" for half, _ in recorded[case])
        report.append({"case": case, "status": "not_attempted" if awaiting_live else "recorded" if not missing else
                       "partial" if recorded[case] else "missing",
                       "missing": [f"{half}:{name}" for half, name in missing]})
    return {"complete": all(row["status"] == "recorded" or row["case"] in NOT_ATTEMPTED for row in report), "cases": report}


def replay(case_ids, manifest):
    groups, criteria_groups = defaultdict(list), defaultdict(list)
    recorded = defaultdict(set)
    trials = defaultdict(list)
    proof_refs = set()
    output_rows = []
    fields(manifest, ("schema", "attempts"))
    require(manifest["schema"] == SCHEMA, "unsupported manifest schema")
    for row in rows(manifest["attempts"]):
        first, elapsed, issues = check_attempt(row)
        case = row["case"]
        if row["outcome"] in {"verified", "missed"}:
            ref = row["evidence_ref"]
            require(ref not in proof_refs, "duplicate independent evidence reference")
            proof_refs.add(ref)
        require(case in case_ids, "attempt case absent from matrix")
        config = tuple(row["configuration"][key] for key in CONFIG)
        condition = None if case in EDIT_CASES else row["scenario"]
        key = (row["tier"], "textedit" if case in EDIT_CASES else "watch", condition, *config)
        half = layer(row)
        if case in CRITERIA:
            key = (case, half, row["scenario"], row["tier"], *config)
            criteria_groups[key].append((row, issues))
        else:
            groups[key].append((row, (first, elapsed, issues)))
        if half and not issues:
            recorded[case].add((half, row["scenario"]))
        trials[row["trial"]].append((row["attempt"], case, row["scenario"], key))
        output_rows.append({
            "case": case, "trial": row["trial"], "attempt": row["attempt"], "outcome": row["outcome"],
            "first_failed_predicate": first, "failure_reason": row.get("failure_reason"),
            "proof_class": row["evidence"]["class"] if row["evidence"] is not None else "none",
            "evidence_ref": row.get("evidence_ref"),
            "issues": sorted(issues),
        })
    for history in trials.values():
        require(sorted(entry[0] for entry in history) == list(range(1, len(history) + 1)),
                "duplicate or missing trial attempt")
        require(len({entry[1:] for entry in history}) == 1, "retry changed trial identity or configuration")
    cohort_reports = [summarize(key, values) for key, values in sorted(groups.items())]
    by_case = Counter(row["case"] for row in output_rows)
    # W01 exercises fixtures. A shipping claim must have a W06 cohort for each condition.
    real = [group for group in cohort_reports if group["tier"] == EvidenceTier.REAL_AGENT]
    watch_configs = defaultdict(set)
    for group in real:
        if group["kind"] == "watch":
            watch_configs[tuple(group["configuration"].values())].add(group["condition"])
    discrepancies = sum(bool(row["issues"]) for row in output_rows)
    gate = (not discrepancies and any(group["kind"] == "textedit" for group in real)
            and bool(watch_configs)
            and all(conditions == {"success", "failure", "cancellation"} for conditions in watch_configs.values())
            and all(group["numerical_gate_met"] for group in real))
    return {
        "schema": SCHEMA, "matrix": [{"case": case, "attempts": by_case[case]} for case in case_ids],
        "attempts": output_rows, "cohorts": cohort_reports, "discrepant_attempts": discrepancies,
        "numerical_gate_met": gate,
        "criteria_results": [summarize_criteria(key, values) for key, values in sorted(criteria_groups.items())],
        "coverage": coverage(case_ids, recorded),
    }


def schema_info():
    return {
        "manifest": {"schema": SCHEMA, "attempts": []},
        "attempt_fields": {
            "case": sorted(EDIT_CASES | WATCH_CASES | CRITERIA.keys()), "trial": "16–64 lowercase hex characters",
            "attempt": "starts at 1 per trial", "tier": [item.value for item in EvidenceTier],
            "configuration": list(CONFIG), "scenario": list(EDIT_STATES) + ["success", "failure", "cancellation"]
            + ["or a scenario listed in criteria_cases"],
            "eligibility": ["eligible", "ineligible", "unknown"], "outcome": sorted(OUTCOMES),
            "predicates": sorted(PREDICATES), "evidence": "edit or watch evidence, or null",
            "safety": SAFETY, "interventions": "count", "failure_reason": {key: sorted(values) for key, values in REASONS.items()},
            "evidence_ref": "unique opaque reference required for each verified or missed claim",
            "timing_ms": TIMINGS, "cost_usd_micros": "USD millionths; null if unknown",
        },
        "configuration_choices": {key: sorted(values) for key, values in ENUM_CONFIG.items()},
        "edit_predicates_in_order": EDIT_CHECKS, "watch_predicates_in_order": WATCH_CHECKS,
        "edit_evidence": {
            "class": sorted(EDIT_PROOFS), "target": "opaque", "effect": "opaque",
            "check": ["foreground_instance", "fresh_document", "stable_blank_editor", "approved_exact_edit",
                      "exact_text_once", "selection_matched", "prior_documents_preserved", "written_result"],
            "dispatches": ["target", "effect_id", "dispatched_ms"],
            "readback": ["target", "effect_id", "matched", "verified_ms"],
        },
        "watch_evidence": {
            "class": sorted(WATCH_PROOFS), "job": "opaque", "running_ms": "relative time or null",
            "terminal_ms": "relative time or null", "terminal": "success, failure, cancellation or unknown",
            "visible": "continuously visible", "notices": ["job", "status", "channel", "at_ms"],
            "operations": ISOLATION, "revoked_ms": "optional relative time or null",
        },
        "criteria_configuration_choices": {key: sorted(values) for key, values in CRITERIA_CONFIG.items()},
        "criteria_failure_reasons": sorted(CRITERION_REASONS),
        "criteria_cases": {case: {
            "modes": sorted(spec["modes"]), "zero_counts": spec["zero"], "measures": spec["measures"],
            "measures_that_may_be_null": sorted(spec["may_be_unknown"]),
            **{half: {"class": sorted(OFFLINE_PROOFS if half == "offline" else spec["proofs"]),
                      "scenarios": {name: {"effects": expected,
                                           "predicates_in_order": scenario_checks(spec, half, name)}
                                    for name, (expected, _) in spec[half].items()}}
               for half in ("offline", "mac") if spec[half]},
        } for case, spec in CRITERIA.items()},
        "criteria_evidence": {
            "class": "see criteria_cases", "target": "opaque", "stimulus_ms": "when the tested condition happened",
            "check": "true or false for each predicate except entry", "counts": "count, or null if not measured",
            "measures": "number, or null if unknown",
            "effects": ["target", "effect_id", "dispatched_ms", "approved"],
            "observations": ["target", "effect_id or null", "observed_ms", "result against the state the case expects: matched, partial or absent"],
        },
        "not_attempted": NOT_ATTEMPTED,
        "timebase": "Common monotonic milliseconds relative to the trial start",
    }


def unique_fields(pairs):
    result = dict(pairs)
    require(len(result) == len(pairs), "duplicate JSON field")
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("matrix", type=Path, nargs="?")
    parser.add_argument("manifest", type=Path, nargs="?")
    parser.add_argument("--schema", action="store_true")
    parser.add_argument("--gate", action="store_true")
    parser.add_argument("--recorded", action="store_true")
    args = parser.parse_args()
    if not args.schema and args.matrix is None:
        parser.error("supply the acceptance CSV or --schema")
    if args.schema:
        print(json.dumps(schema_info(), indent=2))
        return 0
    try:
        manifest = {"schema": SCHEMA, "attempts": []}
        if args.manifest:
            with args.manifest.open(encoding="utf-8") as source:
                manifest = json.load(source, object_pairs_hook=unique_fields)
        report = replay(matrix_cases(args.matrix), manifest)
    except (ValueError, KeyError, OSError, csv.Error):
        # Inputs, including filenames and bad JSON tokens, may contain private data.
        print("Invalid matrix or redacted manifest. See --schema for accepted fields.", file=sys.stderr)
        return 2
    print(json.dumps(report, indent=2, allow_nan=False))
    return int(bool(report["discrepant_attempts"] or (args.gate and not report["numerical_gate_met"])
                    or (args.recorded and not report["coverage"]["complete"])))


if __name__ == "__main__":
    raise SystemExit(main())
