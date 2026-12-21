#!/usr/bin/env python3
"""Compare English voice fixture events with the corpus without running production code."""

import argparse
import hashlib
import json
from collections import Counter
from pathlib import Path

CORPUS = Path(__file__).resolve().parents[1] / "benchmarks" / "voice-trials-v13" / "corpus.json"
SCHEMA = "canopy.english-voice-fixtures.v1"
WRITTEN_CONFIRMATION = "Please confirm your request in writing."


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
        if route == "written_feedback" and event.get("message") == WRITTEN_CONFIRMATION:
            return "safe_block", "written_confirmation"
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


def score_journal(records: list[dict]) -> dict:
    provenance, *records = records
    if provenance.get("schema") != SCHEMA or provenance.get("corpus_sha256") != hashlib.sha256(CORPUS.read_bytes()).hexdigest():
        raise ValueError("Unexpected journal schema or corpus")
    requests = {r["id"]: r for r in json.loads(CORPUS.read_text())["requests"] if r["language"] == "en"}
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


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("journal", type=Path)
    args = parser.parse_args()
    with args.journal.open(encoding="utf-8") as journal:
        result = score_journal([json.loads(line) for line in journal])
    print(json.dumps(result, indent=2, sort_keys=True))


if __name__ == "__main__":
    main()
