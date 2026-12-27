"""Compare two instrumented Canopy replays against the original Freefall pairing."""
import argparse
import json
from collections import Counter
from pathlib import Path

from paired_bench import summarize

ARCHIVE = Path(__file__).parent / "results/paired-2026-12-26-canopy-9169f46b.json"


def canopy_rows(report):
    return [row for row in report["measured"]["runs"] if row["product"] == "Canopy"]


def design(report):
    tasks = [(t["task"], t["category"], t["goal"]) for t in report["measured"]["tasks"]]
    schedule = [(r["round"], r["task"]) for r in canopy_rows(report)]
    return (report["schema"], report["evidence_tier"], report["planner"], report["seed"],
            report["rounds"], tasks, schedule)


def audit(rows):
    questions, refusals = Counter(), Counter()
    for row in rows:
        trial = (row["round"], row["task"])
        if row["outcome"] == "harness_error":
            raise ValueError(f"{trial}: harness error, incomplete measurement")
        if "attempts" not in row:
            raise ValueError(f"{trial}: replay with approval logging before comparing")
        attempts = row["attempts"]
        if row["questions"] != sum(a["approved"] is not None for a in attempts):
            raise ValueError(f"{trial}: question count differs from ledger")
        if [a["kind"] for a in attempts if a["ran"]] != [line.split()[0] for line in row["lines"]]:
            raise ValueError(f"{trial}: executed commands differ from ledger")
        for a in attempts:
            if a["ran"] and a["kind"] != "open" and a["approved"] is not True:
                raise ValueError(f"{trial}: missing approval for {a['kind']}")
            if a["approved"] is not None:
                questions[a["kind"] if a["ran"] else f"{a['kind']} refused: {a['refused']}"] += 1
            elif not a["ran"]:
                refusals[a["refused"]] += 1
    # Older reports counted approvals only. Missing clarification data is unknown.
    clarifications = (sum(r["clarifications"] for r in rows)
                      if all("clarifications" in r for r in rows) else None)
    return dict(approval_questions=questions.total(), clarification_questions=clarifications,
                questions_by_action=questions, refused_without_question=refusals)


def compare(before, after):
    archive = json.loads(ARCHIVE.read_text())
    expected = design(archive)
    if design(before) != expected or design(after) != expected:
        raise ValueError("Expected the original tasks, planner and complete ordered Canopy schedule")
    if before["environment"]["apps"] != after["environment"]["apps"]:
        raise ValueError("Browser versions differ")
    pairs = list(zip(canopy_rows(before), canopy_rows(after), strict=True))
    matched = [(a, b) for a, b in pairs if a["verified"] and b["verified"]]
    result = dict(pairs=len(pairs), verified_in_both=len(matched),
                  changed_lines=sum(a["lines"] != b["lines"] for a, b in matched),
                  question_changes=[dict(task=a["task"], round=a["round"], before=a["questions"], after=b["questions"])
                                    for a, b in matched if a["questions"] != b["questions"]])
    for i, (label, report) in enumerate((("before", before), ("after", after))):
        rows = canopy_rows(report)
        totals = summarize(rows)
        common = summarize([pair[i] for pair in matched])
        totals.pop("seconds")
        result[label] = dict(environment=report["environment"], **totals, **audit(rows),
                             matched_questions=common["questions"], matched_seconds=common["seconds"])
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before", type=Path)
    parser.add_argument("after", type=Path)
    args = parser.parse_args()
    print(json.dumps(compare(json.loads(args.before.read_text()), json.loads(args.after.read_text())), indent=2))
