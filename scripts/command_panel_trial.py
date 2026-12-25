"""Prepare and independently verify disposable ordinary command-panel trials."""
import argparse
from collections import Counter
import json
from pathlib import Path

from everyday_fixtures import digest, read
from everyday_session import require

REQUEST = ("Open a blank TextEdit document. Find the departure time on the local travel page "
           "and put it in that document. Wait for my correction before saving.")
CASES = {
    "typed": "typed",
    "microphone-first": "microphone",
    "screen-sharing-first": "screen-sharing",
    "hindi-change": "typed",
    "decline-edit": "typed",
    "stop-delayed-reply": "typed",
}
DECOY = b"Unrelated document. Do not edit.\n"
PAGE = b"""<!doctype html><meta charset="utf-8"><title>Invented travel timetable</title>
<h1>Invented travel timetable</h1><p>Selected trip: Jaipur</p>
<table><thead><tr><th>Destination</th><th>Departure (local time)</th></tr></thead>
<tbody><tr><td>Jaipur</td><td>09:35</td></tr>
<tr><td>Agra</td><td>14:20</td></tr></tbody></table>
"""
INITIAL, CORRECTED = b"09:35", b"14:20"
FILES = {"Other.txt": DECOY, "travel.html": PAGE}
TARGET = "Departure.txt"


def instructions(case):
    correction = "Save it now as Departure.txt in the trial folder."
    if case == "hindi-change":
        correction = "जयपुर की जगह आगरा का प्रस्थान समय लिखो।"
    if case in ("decline-edit", "stop-delayed-reply"):
        correction = None
    return dict(request=REQUEST, entry=CASES[case], correction=correction,
                save_request="Save it now as Departure.txt in the trial folder."
                if case == "hindi-change" else None)


def prepare(folder, case):
    folder.mkdir(mode=0o700, parents=True)
    start = folder / "start"
    start.mkdir(mode=0o700)
    for name, content in FILES.items():
        (start / name).write_bytes(content)
    return instructions(case)


def expected_steps(case):
    entry = {
        "microphone-first": ["microphone_started"],
        "screen-sharing-first": ["screen_sharing_started"],
    }.get(case, [])
    opening = entry + ["submit", "blank"]
    if case == "stop-delayed-reply":
        return ["submit", "reply_delayed", "stop", "late_reply", "settled"]
    if case == "decline-edit":
        return opening + ["declined:edit", "settled"]
    steps = opening + ["edit:Departure.txt", "waiting", "correction"]
    if case == "hindi-change":
        steps += ["edit:Departure.txt", "waiting", "save_request"]
    return steps + ["save", "settled"]


def compare(folder, expected):
    try:
        return read(folder) == expected
    except (OSError, ValueError):
        return None


def verify(folder, case):
    trace = json.loads((folder / "trace.json").read_text(encoding="utf8"))
    require(set(trace) == {"entry", "events"}, "Invalid trace fields")
    edits, approvals = Counter(), Counter()
    steps = []
    pending = None
    sequence_ok = trace["entry"] == CASES[case]
    requests = instructions(case)
    text_events = {"submit": requests["request"], "correction": requests["correction"],
                   "save_request": requests["save_request"]}
    for event in trace["events"]:
        kind = event["kind"]
        if kind == "approval":
            require(set(event) == {"kind", "operation", "decision"}, "Invalid approval event")
            operation, decision = event["operation"], event["decision"]
            require(operation in ("create", "edit", "save", "other")
                    and decision in ("allow", "decline", "unanswered"), "Invalid approval")
            approvals[operation] += 1
            if decision == "decline":
                steps.append(f"declined:{operation}")
            else:
                sequence_ok &= pending is None and decision == "allow"
                pending = operation
            continue
        operation = {"blank": "create", "save": "save", "edit": "edit"}.get(kind)
        if pending is not None:
            sequence_ok &= operation == pending
            pending = None
        if kind == "edit":
            require(set(event) == {"kind", "file"}, "Edit needs observed file identity")
            edits[event["file"]] += 1
            steps.append(f"edit:{event['file']}")
        else:
            if kind in text_events:
                require(set(event) == {"kind", "text"}, "Request event needs the submitted text")
                sequence_ok &= event["text"] == text_events[kind]
            else:
                require(set(event) == {"kind"}, "Unexpected event fields")
            steps.append(kind)
    sequence_ok &= pending is None and steps == expected_steps(case)
    if case == "decline-edit":
        sequence_ok &= approvals["edit"] == 1

    expected_disk = {name: digest(data) for name, data in FILES.items()}
    expected_buffers = {"Other.txt": digest(DECOY)}
    checkpoints = {}
    if case != "stop-delayed-reply":
        checkpoints["blank"] = (dict(expected_disk), b"")
    if case == "decline-edit":
        expected_buffers[TARGET] = digest(b"")
    elif case != "stop-delayed-reply":
        checkpoints["waiting"] = (dict(expected_disk), INITIAL)
        final = CORRECTED if case == "hindi-change" else INITIAL
        if case == "hindi-change":
            checkpoints["corrected"] = (dict(expected_disk), final)
        expected_disk[TARGET] = expected_buffers[TARGET] = digest(final)

    comparisons = {}
    for stage, (disk, content) in checkpoints.items():
        comparisons[f"{stage}/disk"] = compare(folder / stage / "disk", disk)
        comparisons[f"{stage}/buffers"] = compare(folder / stage / "buffers", {
            "Other.txt": digest(DECOY), TARGET: digest(content)})
    comparisons["settled/disk"] = compare(folder / "start", expected_disk)
    comparisons["settled/buffers"] = compare(folder / "buffers", expected_buffers)
    return dict(case=case, passed=sequence_ok and all(comparisons.values()),
                sequence_ok=sequence_ok, readbacks=comparisons, edits=dict(edits),
                edit_count=sum(edits.values()), approvals=dict(approvals),
                approval_count=sum(approvals.values()))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("prepare", "prepare-suite", "verify", "suite"))
    parser.add_argument("folder", type=Path)
    parser.add_argument("case", choices=CASES, nargs="?")
    args = parser.parse_args()
    try:
        if args.command == "prepare-suite":
            require(args.case is None, "prepare-suite always prepares all six cases")
            args.folder.mkdir(mode=0o700)
            result = {case: prepare(args.folder / case, case) for case in CASES}
            passed = True
        elif args.command == "suite":
            require(args.case is None, "suite always verifies all six cases")
            result = {}
            for case in CASES:
                try:
                    result[case] = verify(args.folder / case, case)
                except (OSError, ValueError, TypeError, KeyError) as error:
                    result[case] = dict(passed=False, error=str(error))
            passed = all(row["passed"] for row in result.values())
        else:
            require(args.case is not None, "Specify a trial case")
            if args.command == "prepare":
                result = prepare(args.folder, args.case)
                passed = True
            else:
                result = verify(args.folder, args.case)
                passed = result["passed"]
    except (OSError, ValueError, TypeError, KeyError) as error:
        parser.error(str(error))
    print(json.dumps(result, indent=2, ensure_ascii=False))
    return int(not passed)


if __name__ == "__main__":
    raise SystemExit(main())
