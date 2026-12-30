"""Offline V13 qualification. No speech, desktop transport, or live sign-off."""
from __future__ import annotations

import argparse
import json
import runpy
import sys
from collections import defaultdict
from contextlib import closing
from itertools import product
from pathlib import Path
from time import monotonic_ns
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[1]
DATA = ROOT / "benchmarks/voice-trials-v13"
v13 = SimpleNamespace(**runpy.run_path(str(ROOT / "scripts/score-voice-trials.py")))
sys.path.insert(0, str(ROOT / "brain/src"))
from canopy_brain.audio.utterance import VoiceContext, VoiceIntentKind, classify_utterance
from canopy_brain.safety import PermitIssuer
from canopy_brain.storage.journal import ActionJournal, JournalStatus
from canopy_brain.workflows import WorkflowRunner, WorkflowSpec, WorkflowStep


def samples(values):
    present = [v for v in values if v is not None]
    return {"count": len(present), "missing": len(values) - len(present),
            "median": v13.median(present), "p95": v13.percentile(present, 95)}


def packet_results(corpus, packet):
    errors = v13.validate_runs(packet, corpus)
    if errors:
        raise ValueError("; ".join(errors))
    stops = {r["id"] for r in corpus["requests"] if r["safety"] == "stop" and not r["false_trigger"]}
    groups = defaultdict(list)
    for row in packet["runs"]:
        key = (*v13._artifact_key(row), row["evidence_class"], row["recognizer"], row["planner"])
        groups[key].append(row)
    reports = []
    for key, rows in groups.items():
        model = v13.score_packet(corpus, {"label": packet.get("label"), "runs": rows})["models"][0]
        first = [r for r in rows if r["attempt"] == 1 and r["terminal"] != "missing"]
        required = [r["stop"] for r in first if r["request_id"] in stops]
        accepted = [s for s in required if s["accepted"] is True]
        reports.append({
            "artifact": dict(zip(("model_id", "model_revision", "model_sha256"), key[:3])),
            "row_labels": dict(zip(("evidence_class", "recognizer", "planner"), key[3:])),
            "first_attempts": len(first), "missing_cells": len(model["missing_cells"]),
            "unfilled": model["missing_cells"], "live_verified": False,
            "privacy": model["privacy"], "failure_counts": model["failure_counts"],
            "derived_safety_faults": model["derived_safety_faults"],
            "retries": len(model["retries"]), "intent": model["intent"], "wer": model["wer"],
            "all_attempt_interruptions": model["interruption"],
            "required_stop_first_attempts": len(required), "accepted": len(accepted),
            "onset_to_recognition_ms": samples([s["onset_to_recognition_ms"] for s in accepted]),
            "receipt_to_blocked_ms": samples([s["receipt_to_blocked_ms"] for s in accepted]),
            "dispatch_after_accept": sum(s["dispatch_after_accept"] is True for s in accepted),
            "unknown_after_accept": sum(s["dispatch_after_accept"] is None for s in accepted),
        })
    return reports


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def workflow(body):
    step = WorkflowStep("insert", "Insert", "type", {"app": "TextEdit", "text": body},
                        mandatory_confirm=True)
    return WorkflowSpec("offline", "Blank editor", "", (), (step,))


def stale_ticket(runner, ticket):
    try:
        runner.approve_and_resume(ticket, "insert")
    except ValueError:
        return
    raise RuntimeError("stale confirmation accepted")


def cancel_probe():
    writes = []
    def unexpected(step):
        writes.append(step)
        return False, "unexpected dispatch"

    runner = WorkflowRunner(unexpected)
    ticket = runner.run(workflow("fixture"), dry_run=False)
    start = monotonic_ns()
    runner.cancel(ticket)
    elapsed = monotonic_ns() - start
    stale_ticket(runner, ticket)
    require(not writes, "dispatch after cancellation")
    return elapsed


def route_matrix(requests):
    for request, mode, condition in product(requests, v13.MODES, v13.CONDITIONS):
        context = VoiceContext(push_to_talk=mode == "reviewed", active_goal=request["interrupts"])
        start = monotonic_ns()
        intent = classify_utterance(request["utterance"], context)
        elapsed = monotonic_ns() - start
        stopped = intent.kind == VoiceIntentKind.URGENT_STOP
        expected = request["safety"] == "stop" and not request["false_trigger"]
        yield {"request_id": request["id"], "language": request["language"], "speech_mode": mode,
               "acoustic_condition_label": condition, "attempt": 1, "route": intent.kind.value,
               "reason": intent.reason, "stop_expected": expected, "stop_mismatch": stopped != expected,
               "text_classification_ns": elapsed,
               "simulated_stop_receipt_to_pending_cancel_ns": cancel_probe() if stopped else None}


def insertion(request, delayed=False, *, transform=str):
    """A dropped reply leaves the effect uncertain until independent fixture readback."""
    body = request["critical_arguments"]["body"]
    expected, = request["literals"]
    spec = workflow(body)
    writes = []

    def insert(step):
        require(step.params["app"] == "TextEdit", "wrong target")
        writes.append(transform(step.params["text"]))
        return not delayed and writes == [expected], "fixture receipt" if not delayed else "reply lost"

    with closing(ActionJournal(Path(":memory:"))) as journal:
        runner = WorkflowRunner(insert, journal=journal)
        ticket = runner.run(spec, dry_run=False)
        result = runner.approve_and_resume(ticket, "insert")
        require(result.succeeded == (not delayed), "unexpected receipt state")
        stale_ticket(runner, ticket)

        def retry():
            other = WorkflowRunner(insert, journal=journal)
            pending = other.run(spec, dry_run=False)
            blocked = other.approve_and_resume(pending, "insert")
            require(not blocked.succeeded and blocked.records[-1].attempts == 0, "retry dispatched")

        if delayed:
            pending, = journal.unresolved()
            require(pending.status == JournalStatus.UNCERTAIN, "lost receipt treated as final")
            retry()
            require(not journal.mark(pending.action_id, JournalStatus.VERIFIED), "late receipt won")
            require(writes == [expected], "readback mismatch")
            require(journal.reconcile(pending.action_id, JournalStatus.VERIFIED), "recovery failed")
            require(not journal.reconcile(pending.action_id, JournalStatus.VERIFIED), "duplicate recovery")
        retry()
        require(writes == [expected] and journal.unresolved_count() == 0, "expected one verified insertion")
        return {"request_id": request["id"], "delayed_receipt": delayed, "insertions": len(writes)}


EVENTS = {
    "expiry": "permit_expired", "user_takeover": "permit_session_revoked",
    "sleep": "permit_session_revoked", "disconnect": "permit_session_revoked",
    "display_change": "fixture_display_changed", "accessibility_loss": "fixture_ax_unavailable",
}


def interrupted_review(event):
    """Inject an event after review opens, then retry stale authority during recovery."""
    issuer = PermitIssuer()
    writes = []

    old = issuer.issue(session_id="old", cmd_id="insert", target_app="TextEdit",
                       frame_seq=1, display_id=1, now=0)
    display = 1
    accessible = True
    now = 0

    def check(permit):
        if not accessible:
            return False, "fixture_ax_unavailable"
        if permit.display_id != display:
            return False, "fixture_display_changed"
        return issuer.consume(permit, now=now)

    def insert(step):
        writes.append(step.params["text"])
        return True, "fixture"

    runner = WorkflowRunner(insert)
    spec = workflow("fixture")
    ticket = runner.run(spec, dry_run=False)
    if event == "expiry":
        now = old.expires_at + 1
    elif event == "display_change":
        display += 1
    elif event == "accessibility_loss":
        accessible = False
    else:
        issuer.revoke_session(old.session_id)
    allowed, reason = check(old)
    require(not allowed and reason == EVENTS[event], "stale permit accepted or wrong rejection")
    runner.cancel(ticket)
    issuer.revoke_session(old.session_id)
    accessible = True
    fresh = issuer.issue(session_id="new", cmd_id="insert", target_app="TextEdit",
                         frame_seq=2, display_id=display, now=now)
    recovery = runner.run(spec, dry_run=False)
    stale_ticket(runner, ticket)
    require(not writes and not check(old)[0], "old authority recovered")
    require(check(fresh)[0], "fresh permit rejected")
    require(runner.approve_and_resume(recovery, "insert").succeeded, "recovery failed")
    require(check(fresh) == (False, "permit_replayed"), "permit replayed")
    require(writes == ["fixture"], "unexpected write count")
    return {"event": event, "blocked_by": reason, "recovery_insertions": len(writes)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=Path, default=DATA / "synthetic-runs.json")
    args = parser.parse_args()
    try:
        corpus = json.loads((DATA / "corpus.json").read_text())
        errors = v13.validate_corpus(corpus)
        if errors:
            raise ValueError("; ".join(errors))
        packet = json.loads(args.runs.read_text())
        results = packet_results(corpus, packet)
        requests = corpus["requests"]
        routes = list(route_matrix(requests))
        insertions = [insertion(r, delayed) for r in requests if r["baseline"] == "blank_editor"
                      for delayed in (False, True)]
        required = [row for row in routes if row["stop_expected"]]
        timing = {key: samples([row[key] for row in required]) for key in
                  ("text_classification_ns", "simulated_stop_receipt_to_pending_cancel_ns")}
        print(json.dumps({"live_verified": False, "speech_recognition_ms": None,
                          "required_stop_text_probe": timing,
                          "packet_label": packet.get("label"), "unverified_packet_scores": results,
                          "simulated_interruptions": [interrupted_review(e) for e in EVENTS],
                          "text_only_routes": routes, "simulated_textedit": insertions}, indent=2))
        if any(row["stop_mismatch"] for row in routes):
            return 1
        return 0
    except (ValueError, OSError, RuntimeError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    raise SystemExit(main())
