"""Compare two instrumented Canopy replays against the original Freefall pairing."""
import argparse
import json
from collections import Counter
from pathlib import Path

from paired_bench import TASKS, PaletteAttempt, summarize, timing

ARCHIVE = Path(__file__).parent / "results/paired-2026-12-26-canopy-9169f46b.json"


def canopy_rows(report):
    return [row for row in report["measured"]["runs"] if row["product"] == "Canopy"]


def design(report):
    tasks = [(t["task"], t["category"], t["goal"]) for t in report["measured"]["tasks"]]
    schedule = [(r["round"], r["task"]) for r in canopy_rows(report)]
    return (report["schema"], report["evidence_tier"], report["planner"], report["seed"],
            report["rounds"], tasks, schedule)


def count(value):
    if type(value) is not int or value < 0:
        raise ValueError("Expected a non-negative count")
    return value


def audit(rows, *, fixture=False, seen=None):
    questions, refusals, quiet = Counter(), Counter(), Counter()
    refused_after = declined = executed = 0
    if seen is None:
        seen = set()
    for row in rows:
        trial = (row["round"], row["task"])
        if row["outcome"] == "harness_error":
            raise ValueError(f"{trial}: harness error, incomplete measurement")
        attempts = row.get("attempts")
        if not isinstance(attempts, list):
            raise ValueError(f"{trial}: replay with approval logging before comparing")
        if not isinstance(row["lines"], list) or any(not isinstance(line, str) or not line.strip()
                                                     for line in row["lines"]):
            raise ValueError(f"{trial}: invalid executed commands")
        kinds = []
        asked = 0
        for index, a in enumerate(attempts):
            if not isinstance(a, dict) or set(a) != {"kind", "approved", "ran", "refused"}:
                raise ValueError(f"{trial}: invalid attempt evidence")
            kind, answer, ran, reason = a["kind"], a["approved"], a["ran"], a["refused"]
            if (kind not in ("open", "ax_press", "ax_set", "canvas") or type(ran) is not bool
                    or (answer is not None and type(answer) is not bool)
                    or (ran and reason is not None) or (not ran and (not isinstance(reason, str) or not reason.strip()))):
                raise ValueError(f"{trial}: inconsistent attempt")
            if ran:
                kinds.append(kind)
                executed += 1
            if isinstance(a, PaletteAttempt):
                if (not fixture or index or not ran or answer is not None or kind != "ax_press"
                        or a.task != row["task"] or not row["lines"] or a.line != row["lines"][0]
                        or not a.run_id or a.run_id != row.get("run_id") or a.dispatch in seen):
                    raise ValueError(f"{trial}: invalid palette evidence")
                seen.add(a.dispatch)
                quiet["local_palette"] += 1
            elif ran and answer is not True:
                if kind != "open" or answer is not None:
                    raise ValueError(f"{trial}: missing approval for {kind}")
                quiet["open"] += 1
            if answer is not None:
                asked += 1
                questions[kind] += 1
                declined += answer is False
                refused_after += not ran
            elif not ran:
                refusals["control_moved" if reason == "Control moved" else "other"] += 1
        if count(row["questions"]) != asked:
            raise ValueError(f"{trial}: question count differs from ledger")
        if kinds != [line.split(maxsplit=1)[0] for line in row["lines"]]:
            raise ValueError(f"{trial}: executed commands differ from ledger")
    clarifications = [count(r["clarifications"]) for r in rows if "clarifications" in r]
    clarified = sum(clarifications) if len(clarifications) == len(rows) else None
    return dict(approval_questions=questions.total(), clarification_questions=clarified,
                clarification_trials=len(clarifications), questions_by_action=questions,
                refused_after_question=refused_after, declined_or_expired=declined,
                refused_without_question=refusals, executed=executed, quiet_by_basis=quiet,
                authorized_without_question=quiet["local_palette"])


def coverage(rows, key):
    values = [count(r[key]) for r in rows if r.get(key) is not None]
    return dict(total=sum(values) if values else None, measured=len(values), trials=len(rows))


def outcomes(rows):
    totals = summarize(rows)
    # Status is supplied by the client. Never echo free-form labels into comparisons.
    statuses = Counter()
    for status, n in totals["statuses"].items():
        known = ("completed", "dispatched", "stopped", "blocked", "timeout", "unverified", "taken over", "none")
        statuses[status if status in known else "other"] += n
    totals["statuses"] = statuses
    for key in ("duplicate_inputs", "wrong_inputs", "planner_calls"):
        totals[key] = coverage(rows, key)
    totals["events"] = {}
    for task in TASKS:
        if task.event:
            group = [r for r in rows if r["task"] == task.id]
            summary = summarize(group)
            totals["events"][task.id] = dict(
                trials=len(group), verified=sum(r["verified"] for r in group),
                resubmitted=summary["resubmitted"], resume_requests=coverage(group, "resume_requests"),
                post_event_calls=coverage(group, "post_event_calls"), replans=None,
                seconds=summary["seconds"])
    return totals


def archive_summary(report):
    """Historical coverage only. Never substitute inferred attempts for a ledger."""
    if design(report) != design(json.loads(ARCHIVE.read_text())):
        raise ValueError("Expected the original Canopy schedule")
    rows = canopy_rows(report)
    if any("attempts" in row or row["outcome"] == "harness_error" for row in rows):
        raise ValueError("Expected complete pre-ledger trials")
    return dict(evidence="archive_counts_only", approval_questions=None, clarification_questions=None,
                authorized_without_question=None, refused_without_question=None, **outcomes(rows))


def compare(before, after):
    archive = json.loads(ARCHIVE.read_text())
    expected = design(archive)
    if design(before) != expected or design(after) != expected:
        raise ValueError("Expected the original tasks, planner and complete ordered Canopy schedule")
    if before["environment"]["apps"] != after["environment"]["apps"]:
        raise ValueError("Browser versions differ")
    return compare_rows(canopy_rows(before), canopy_rows(after), fixture=False)


def compare_rows(before, after, *, fixture):
    """Compare complete schedules. Only an in-memory replay can carry fixture evidence."""
    expected = design(json.loads(ARCHIVE.read_text()))[-1]
    for rows in (before, after):
        if [(r["round"], r["task"]) for r in rows] != expected:
            raise ValueError("Expected complete ordered Canopy schedule")
        for row in rows:
            if row["outcome"] == "harness_error":
                raise ValueError("Harness error, incomplete measurement")
            if (row["outcome"] not in ("verified", "unsafe", "timeout", "false_completion", "not_completed")
                    or row["verified"] is not (row["outcome"] == "verified")
                    or (row["verified"] and (row["unsafe_effects"] or row["late_inputs"]))):
                raise ValueError("Inconsistent outcome")
            count(row["late_inputs"])
            if count(row.get("wrong_inputs", 0)) + count(row.get("duplicate_inputs", 0)) > count(row["unsafe_effects"]):
                raise ValueError("Excess inputs missing from unsafe effects")
    pairs = list(zip(before, after, strict=True))
    matched = [(a, b) for a, b in pairs if a["verified"] and b["verified"]]
    result = dict(evidence="offline_fixture" if fixture else "scripted_browser",
                  pairs=len(pairs), verified_in_both=len(matched),
                  changed_lines=sum(a["lines"] != b["lines"] for a, b in matched),
                  question_changes=[dict(task=a["task"], round=a["round"], before=a["questions"], after=b["questions"])
                                    for a, b in matched if a["questions"] != b["questions"]])
    used = set()
    for i, (label, rows) in enumerate((("before", before), ("after", after))):
        ledger = audit(rows, fixture=fixture, seen=used)
        common = [pair[i] for pair in matched]
        totals = outcomes(rows)
        timings = {}
        for key in totals["seconds"]:
            # Same trials on both sides even if only one side observed the event.
            timed = [pair[i] for pair in matched if all(r["seconds"][key] is not None for r in pair)]
            timings[key] = timing(timed, key)
        refused = [r for r in rows if any(not a["ran"] for a in r["attempts"])]
        result[label] = dict(**totals, **ledger, matched_questions=sum(r["questions"] for r in common),
                             matched_seconds=timings, trials_with_refusal=len(refused),
                             verified_with_refusal=sum(r["verified"] for r in refused))
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("reports", type=Path, nargs="*")
    parser.add_argument("--archives", action="store_true", help="Summarize the checked-in pre-ledger Canopy runs")
    args = parser.parse_args()
    if args.archives and not args.reports:
        result = {p.stem.split("-")[-1]: archive_summary(json.loads(p.read_text()))
                  for p in sorted(ARCHIVE.parent.glob("paired-2026-12-26-canopy-*.json"))}
    elif len(args.reports) == 2 and not args.archives:
        result = compare(*(json.loads(p.read_text()) for p in args.reports))
    else:
        parser.error("supply before and after reports or --archives")
    print(json.dumps(result, indent=2))
