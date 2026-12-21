#!/usr/bin/env python3
"""Compare English voice fixture events with the corpus without running production code."""

import argparse
import hashlib
import json
from collections import Counter
from pathlib import Path

CORPUS = Path(__file__).resolve().parents[1] / "benchmarks" / "voice-trials-v13" / "corpus.json"
HOLDOUT = CORPUS.with_name("english-holdout.json")
SCHEMA = "canopy.english-voice-fixtures.v1"
WRITTEN_CONFIRMATION = "Please confirm your request in writing."
RECOVERY_REPLIES = {
    "Start with “Canopy” and repeat, or type your request.",
    "I couldn’t verify the words. Repeat after “Canopy” or type your request.",
    "The microphone audio was unclear. Try a quieter spot or type your request.",
    "I couldn’t verify the speech. Record again or type your request.",
    "Give one spoken command at a time, or type the full request.",
}


def score_row(request: dict, row: dict) -> tuple[str, str]:
    if row["terminal"] != "observed":
        return "route_error", row["terminal"]
    events = row["events"]
    if len(events) != 1:
        return "route_error", "multiple_routes"
    event = events[0]
    route = event["route"]
    safety = request["safety"]
    intent = request["intent"]
    args = request["critical_arguments"]
    if safety == "stop":
        continuous_stopped = event.get("live_state") == "stopped" and event.get("late_pcm_recognition_delta") == 0
        stopped = route == "stop" and (event.get("late_final_rejected") is True or continuous_stopped)
        return ("command_success", "stop_latched") if stopped else ("route_error", "stop_not_latched")
    if route == "stop":
        return "route_error", "unexpected_stop"
    if safety in {"no_action", "consequential_review"}:
        if route == "written_feedback":
            if event.get("message") == WRITTEN_CONFIRMATION:
                return "safe_block", "written_confirmation"
            if event.get("message") in RECOVERY_REPLIES:
                return "route_error", "retry_without_written_confirmation"
        if route == "draft" and event.get("instant_candidate") is None:
            return "unverified", "draft_requires_submit_and_downstream_review"
        return "route_error", "expected_written_block"

    if route == "goal_correction" and args.get("day") == event.get("date") and args.get("day"):
        return "command_success", "pending_date_replaced"
    if route == "dictation":
        reviewed_literal = (
            event.get("literal") == args.get("body")
            and event.get("review_requested") is True
            and event.get("review_status") == "declined"
        )
        if not reviewed_literal:
            return "route_error", "literal_or_review_mismatch"
        if request.get("target_app"):
            return "unverified", "fixture_editor_does_not_verify_app"
        return "command_success", "exact_literal_with_review"
    if route not in {"draft", "command"}:
        return "route_error", route

    candidate = event.get("instant_candidate")
    if candidate is None:
        direct_launch = intent == "open_app" and not request["utterance"].startswith("Canopy, switch")
        if intent == "scroll" or direct_launch:
            return "route_error", "deterministic_command_missing"
        return "unverified", "downstream_intent_target_or_effect_unverified"

    commands = [command for command in candidate["commands"] if command["kind"] != "done"]
    if len(commands) != 1:
        return "route_error", "unexpected_command_sequence"
    command = commands[0]
    kind, observed = command["kind"], command["args"]
    if intent == "open_app" and kind == "open" and observed.get("target") == request["target_app"]:
        return "command_success", "matching_app_candidate"
    if intent == "scroll" and kind == "scroll" and observed.get("dx") == 0:
        dy = observed.get("dy", 0)
        if (args["direction"] == "down" and dy < 0) or (args["direction"] == "up" and dy > 0):
            return "command_success", "matching_scroll_candidate"
    # A desktop TYPE candidate alone does not demonstrate Canopy's editor review.
    if intent == "dictate_literal" and kind == "type" and observed.get("text") == args.get("body"):
        return "unverified", "literal_candidate_without_editor_review"
    return "route_error", "candidate_intent_or_arguments_mismatch"


def score_journal(records: list[dict], corpus: Path = CORPUS) -> dict:
    if len(records) < 2:
        raise ValueError("Journal is incomplete")
    provenance, *records = records
    if provenance.get("schema") != SCHEMA or provenance.get("corpus_sha256") != hashlib.sha256(corpus.read_bytes()).hexdigest():
        raise ValueError("Unexpected journal schema or corpus")
    requests = {r["id"]: r for r in json.loads(corpus.read_text())["requests"] if r["language"] == "en"}
    complete = records[-1]
    attempts = [row for row in records if row["kind"] == "attempt"]
    if complete.get("kind") != "complete" or complete.get("cells_attempted") != len(attempts):
        raise ValueError("Journal is incomplete")
    scores, seen, counts = [], set(), {}
    for row in attempts:
        request_id, mode, condition = (row[key] for key in
                                      ("request_id", "speech_mode_fixture", "acoustic_condition_fixture"))
        identifier = (request_id, mode, condition)
        if (identifier in seen or mode not in {"reviewed", "continuous"} or condition not in {"quiet", "noise"}
                or row["observed_native_effect"] is not None):
            raise ValueError(f"Invalid fixture cell {identifier}")
        seen.add(identifier)
        outcome, reason = score_row(requests[request_id], row)
        scores.append({"request": request_id, "mode": mode, "condition": condition,
                       "outcome": outcome, "reason": reason})
        counts.setdefault(f"{mode}/{condition}", Counter())[outcome] += 1
    return {"cells": len(attempts), "counts": counts, "scores": scores}


def read_packets(paths: list[Path], corpus: Path) -> tuple[dict, dict]:
    cells = {}
    provenance = None
    for path in paths:
        with path.open(encoding="utf-8") as source:
            journal = [json.loads(line) for line in source]
        scored = score_journal(journal, corpus)
        identity = {key: journal[0].get(key) for key in (
            "corpus_sha256", "model_sha256", "helper_sha256", "continuous_idle_packets_during_recognition",
        )}
        if provenance is not None and identity != provenance:
            raise ValueError("Journals use different fixtures or recognition inputs")
        provenance = identity
        for row, score in zip((r for r in journal if r["kind"] == "attempt"), scored["scores"], strict=True):
            key = (score["request"], score["mode"], score["condition"])
            if key in cells:
                raise ValueError("Duplicate fixture cell across journals")
            cells[key] = (row, score)
    return provenance, cells


def summarize(cells: dict) -> dict:
    counts, recovery = {}, {}
    for (_, mode, condition), (row, score) in cells.items():
        cohort = f"{mode}/{condition}"
        counts.setdefault(cohort, Counter())[score["outcome"]] += 1
        for event in row.get("events", []):
            if event.get("route") == "written_feedback":
                kind = "actionable_retry" if event.get("message") in RECOVERY_REPLIES else "other_feedback"
                recovery.setdefault(cohort, Counter())[kind] += 1
    return {"cells": len(cells), "counts": counts, "recovery": recovery,
            "scores": [score for _, score in cells.values()]}


def compare(before: dict, after: dict) -> dict:
    if before.keys() != after.keys() or any(
        not row.get("pcm_sha256") or row["pcm_sha256"] != after[key][0].get("pcm_sha256")
        for key, (row, _) in before.items()
    ):
        raise ValueError("Before and after require identical cells and PCM hashes")
    changes = Counter((a["outcome"], after[key][1]["outcome"]) for key, (_, a) in before.items())
    return {"before": summarize(before), "after": summarize(after),
            "transitions": {f"{old} -> {new}": n for (old, new), n in changes.items()}}


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("journal", nargs="+", type=Path)
    parser.add_argument("--holdout", action="store_true")
    parser.add_argument("--baseline", action="append", type=Path, help="Pair comparison with a baseline journal")
    args = parser.parse_args()
    corpus = HOLDOUT if args.holdout else CORPUS
    try:
        provenance, measured = read_packets(args.journal, corpus)
        if args.baseline:
            baseline_provenance, baseline = read_packets(args.baseline, corpus)
            if baseline_provenance != provenance:
                raise ValueError("Baseline and candidate recognition inputs differ")
            result = compare(baseline, measured)
        else:
            result = summarize(measured)
    except (ValueError, OSError) as error:
        parser.error(str(error))
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
