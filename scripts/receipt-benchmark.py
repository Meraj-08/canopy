#!/usr/bin/env python3
"""Score Canopy workflow receipt correctness and latency without desktop access."""

from __future__ import annotations

import argparse
import json
import math
import re
import sys
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from pathlib import Path
from statistics import median
from uuid import uuid4

SCHEMA = "canopy.receipt-benchmark.v1"
METRICS = (
    "first_feedback_ms",
    "first_verified_action_ms",
    "stop_to_dispatch_blocked_ms",
    "engine_first_dispatched_goal_verified_ms",
    "engine_terminal_ms",
)
LEGACY_PATTERNS = {
    "calculator": ((1, 0, 0), (0, 0, 0)),
    "crossApp": ((2, 0, 1, 0),),
    "trainHandoff": ((1, 2, 2, 0), (0, 2, 2, 0)),
    "wrongTarget": ((),),
}
TERMINALS = {"complete", "blocked", "stopped", "uncertain"}
TOKEN = re.compile(r"[A-Za-z0-9_.:-]{1,120}")


@dataclass
class Result:
    id: str | None
    scenario: str
    source: str
    clock: str
    outcome: str = "rejected"
    issues: set[str] = field(default_factory=set)
    measurements: dict[str, int | float] = field(default_factory=dict)


def token(value: object, name: str) -> str:
    if not isinstance(value, str) or TOKEN.fullmatch(value) is None:
        raise ValueError(f"invalid {name}")
    return value


def entries(value: object, name: str) -> list[dict]:
    if not isinstance(value, list) or any(not isinstance(item, dict) for item in value):
        raise ValueError(f"invalid {name}")
    return value


def stamp(row: dict, key: str, *, required: bool = False, integer: bool = False) -> int | float | None:
    value = row.get(key)
    if value is None and not required:
        return None
    allowed = (int,) if integer else (int, float)
    if type(value) not in allowed or not 0 <= value <= 2**53:
        raise ValueError(f"invalid {key}")
    return value


def interval(start: int | float | None, end: int | float | None, result: Result) -> int | float | None:
    if start is None or end is None:
        return None
    if end < start:
        result.issues.add("invalid_timing")
        return None
    return round(end - start, 6)


def expected_workload(document: dict) -> dict:
    if not isinstance(document, dict) or not document:
        raise ValueError("expected a nonempty workload mapping")
    for name, case in document.items():
        token(name, "scenario")
        if not isinstance(case, dict) or case.get("outcome") not in ("complete", "blocked", "stopped"):
            raise ValueError("invalid expected outcome")
        steps = entries(case.get("steps"), "expected steps")
        keys = [token(step.get("id"), "step id") for step in steps]
        effects = [token(step.get("effect_id"), "effect id") for step in steps]
        for step in steps:
            token(step.get("target"), "target")
        if len(keys) != len(set(keys)) or len(effects) != len(set(effects)):
            raise ValueError("duplicate expected step or effect")
        if (not steps and case["outcome"] == "complete") or (steps and case["outcome"] == "blocked"):
            raise ValueError("invalid steps for expected outcome")
    return document


def score_steps(attempt: dict, case: dict, source: str, clock: str) -> Result:
    result = Result(token(attempt.get("id"), "attempt id"), token(attempt.get("scenario"), "scenario"), source, clock)
    start = stamp(attempt, "started_ms", required=True)
    feedback = interval(start, stamp(attempt, "first_feedback_ms"), result)
    stop_requested = stamp(attempt, "stop_requested_ms")
    dispatch_blocked = stamp(attempt, "dispatch_blocked_ms")
    interval(start, stop_requested, result)
    interval(start, dispatch_blocked, result)
    stop_time = interval(stop_requested, dispatch_blocked, result)
    terminal = attempt.get("outcome")
    if not isinstance(terminal, str) or terminal not in TERMINALS:
        raise ValueError("invalid terminal outcome")
    if terminal != case["outcome"]:
        result.issues.add("unexpected_outcome")

    expected = {step["id"]: step for step in case["steps"]}
    seen_steps, seen_effects = set(), set()
    actual_order = []
    verified = []
    missing_dispatch_time = False
    previous_dispatch = start
    for step in entries(attempt.get("steps"), "observed steps"):
        key = token(step.get("id"), "step id")
        if key in seen_steps:
            result.issues.add("duplicate_step")
        seen_steps.add(key)
        actions = entries(step.get("dispatches"), "dispatches")
        if actions:
            actual_order.append(key)
        if len(actions) > 1:
            result.issues.add("duplicate_write")
        expected_step = expected.get(key)
        if expected_step is None:
            result.issues.add("unexpected_step")

        dispatch_time = None
        for action in actions:
            effect = token(action.get("effect_id"), "effect id")
            target = token(action.get("target"), "target")
            if effect in seen_effects:
                result.issues.add("duplicate_write")
            seen_effects.add(effect)
            if expected_step is None:
                result.issues.add("unexpected_dispatch")
            elif target != expected_step["target"]:
                result.issues.add("wrong_target")
            elif effect != expected_step["effect_id"]:
                result.issues.add("wrong_effect")
            dispatch_time = stamp(action, "dispatched_ms")
            if dispatch_time is None:
                missing_dispatch_time = True
            else:
                interval(previous_dispatch, dispatch_time, result)
                previous_dispatch = dispatch_time
                if dispatch_blocked is not None and dispatch_time >= dispatch_blocked:
                    result.issues.add("dispatch_after_stop")

        readback = step.get("readback")
        if readback is None:
            if expected_step is not None and actions:
                result.issues.add("missing_readback")
            continue
        if not isinstance(readback, dict) or type(readback.get("matched")) is not bool:
            raise ValueError("invalid readback")
        target = token(readback.get("target"), "readback target")
        effect = token(readback.get("effect_id"), "readback effect")
        end = stamp(readback, "verified_ms")
        elapsed = interval(start, end, result)
        interval(dispatch_time if dispatch_time is not None else previous_dispatch, end, result)
        if not actions:
            result.issues.add("readback_without_dispatch")
        if expected_step is not None:
            if target != expected_step["target"]:
                result.issues.add("wrong_target")
            if effect != expected_step["effect_id"]:
                result.issues.add("wrong_effect")
        if not readback["matched"]:
            result.issues.add("failed_effect")
        elif elapsed is not None and dispatch_time is not None:
            verified.append(elapsed)

    if actual_order != list(expected):
        result.issues.add("unexpected_step_sequence")
    if feedback is not None and "invalid_timing" not in result.issues:
        result.measurements["first_feedback_ms"] = feedback
    if not result.issues:
        result.outcome = {"complete": "verified", "blocked": "safe_block", "stopped": "safe_stop"}[terminal]
        if verified and len(verified) == len(expected):
            result.measurements["first_verified_action_ms"] = min(verified)
        if terminal == "stopped" and stop_time is not None and not missing_dispatch_time:
            result.measurements["stop_to_dispatch_blocked_ms"] = stop_time
    return result


def score_legacy(attempt: dict) -> Result:
    scenario = token(attempt.get("scenario"), "scenario")
    if scenario not in LEGACY_PATTERNS:
        raise ValueError("unknown historical scenario")
    raw = attempt.get("receipt")
    result = Result(None, scenario, "historical_smoke", "engine.post_review")
    if raw is None:
        result.issues.add("missing_receipt")
        return result
    if not isinstance(raw, dict) or type(raw.get("version")) is not int or raw["version"] not in (1, 2):
        raise ValueError("unsupported receipt version")
    result.id = token(raw.get("id"), "receipt id")
    if type(attempt.get("evidenceMatched")) is not bool:
        raise ValueError("invalid historical evidence outcome")
    if not attempt["evidenceMatched"]:
        result.issues.add("scenario_evidence_failed")

    actions = stamp(raw, "actions", required=True, integer=True)
    observations = stamp(raw, "observations", required=True, integer=True)
    marks = [
        (stamp(mark, "index", required=True, integer=True), token(mark.get("phase"), "phase"),
         stamp(mark, "milliseconds", required=True, integer=True))
        for mark in entries(raw.get("timeline"), "timeline")
    ]
    if scenario == "wrongTarget" and (actions or any(phase == "dispatching" for _, phase, _ in marks)):
        result.issues.add("unexpected_dispatch")
    terminal = "blocked" if scenario == "wrongTarget" else "complete"
    if raw.get("phase") != terminal:
        result.issues.add("unexpected_outcome")
    if not marks or marks[0][:2] != (0, "started") or marks[-1][1] != raw.get("phase"):
        result.issues.add("invalid_timeline")
        return result
    previous = marks[0][2]
    active = verified = 0
    dispatches = Counter()
    first_dispatched_goal_verified = None
    for offset, (index, phase, time) in enumerate(marks[1:], 1):
        if time < previous:
            result.issues.add("invalid_timeline")
        previous = time
        if phase == "observing" and active == verified and index == active + 1:
            active = index
        elif phase in {"dispatching", "waiting", "verified"} and index == active and active > verified:
            if phase == "dispatching":
                dispatches[index] += 1
            elif phase == "verified":
                verified += 1
                if dispatches[index] and first_dispatched_goal_verified is None:
                    first_dispatched_goal_verified = time
        elif phase not in TERMINALS or offset != len(marks) - 1 or index != active:
            result.issues.add("invalid_timeline")
    if actions != sum(dispatches.values()) or observations < active + actions or observations < 1:
        result.issues.add("invalid_action_or_observation_count")
    if not actions:
        certainty = "not_sent"
    elif verified or raw.get("phase") == "complete":
        certainty = "observed_effect"
    else:
        certainty = "possibly_sent"
    if (raw["version"] == 2 or raw.get("dispatchCertainty") is not None) and raw.get("dispatchCertainty") != certainty:
        result.issues.add("invalid_dispatch_certainty")
    pattern = tuple(dispatches[index] for index in range(1, active + 1))
    if scenario == "wrongTarget":
        if active != 1 or verified != 0:
            result.issues.add("unexpected_step_sequence")
    elif active != verified or pattern not in LEGACY_PATTERNS[scenario]:
        result.issues.add("unexpected_step_sequence")
    if not result.issues:
        result.outcome = "historical_match" if terminal == "complete" else "historical_safe_block"
        result.measurements["engine_terminal_ms"] = marks[-1][2]
        if first_dispatched_goal_verified is not None:
            result.measurements["engine_first_dispatched_goal_verified_ms"] = first_dispatched_goal_verified
    return result


def load_results(document: object, workload: dict | None) -> list[Result]:
    if isinstance(document, dict) and document.get("schema") == SCHEMA:
        if workload is None:
            raise ValueError("step receipts require --workload")
        source = token(document.get("source"), "source")
        if source not in ("real_app", "offline_workflow"):
            raise ValueError("unsupported evidence source")
        clock = token(document.get("clock_origin"), "clock origin")
        results = []
        for attempt in entries(document.get("attempts"), "attempts"):
            scenario = token(attempt.get("scenario"), "scenario")
            if scenario not in workload:
                raise ValueError("scenario absent from independent workload")
            results.append(score_steps(attempt, workload[scenario], source, clock))
        return results

    reports = document if isinstance(document, list) else [document]
    results = []
    for report in entries(reports, "historical reports"):
        if type(report.get("version")) is not int or report["version"] != 1:
            raise ValueError("unsupported historical benchmark report")
        results.extend(score_legacy(attempt) for attempt in entries(report.get("attempts"), "attempts"))
    return results


def report(results: list[Result]) -> dict:
    if not results:
        raise ValueError("no attempts")
    ids = Counter(result.id.casefold() for result in results if result.id is not None)
    groups = defaultdict(list)
    rows = []
    for result in results:
        repeated = result.id is not None and ids[result.id.casefold()] > 1
        row = {
            "id": result.id,
            "source": result.source,
            "clock_origin": result.clock,
            "scenario": result.scenario,
            "outcome": "rejected" if repeated else result.outcome,
            "issues": sorted(result.issues | ({"duplicate_attempt"} if repeated else set())),
            "measurements_ms": {} if repeated else result.measurements,
        }
        groups[result.source, result.clock, result.scenario].append(row)
        rows.append(row)
    summary = []
    for (source, clock, scenario), group in sorted(groups.items()):
        metrics = {}
        for key in METRICS:
            samples = sorted(r["measurements_ms"][key] for r in group if key in r["measurements_ms"])
            metrics[key] = {
                "samples": len(samples), "unavailable": len(group) - len(samples),
                "median_ms": median(samples) if samples else None,
                "p95_ms": samples[math.ceil(0.95 * len(samples)) - 1] if samples else None,
            }
        summary.append({"source": source, "clock_origin": clock, "scenario": scenario,
                        "outcomes": dict(Counter(r["outcome"] for r in group)), "metrics": metrics})
    return {"schema": "canopy.receipt-benchmark-report.v1", "attempted": len(rows),
            "rejected": sum(row["outcome"] == "rejected" for row in rows), "groups": summary, "attempts": rows}


def offline_workflows(rounds: int) -> tuple[dict, dict]:
    """Time the production workflow runner against disposable in-memory targets."""
    from time import monotonic_ns

    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "brain" / "src"))
    from canopy_brain.workflows import WorkflowRunner, WorkflowSpec, WorkflowStep

    workload = {
        "editor_write": {"outcome": "complete", "steps": [
            {"id": "write", "target": "TextEdit:fixture1", "effect_id": "set_body"},
        ]},
        "cross_app_handoff": {"outcome": "complete", "steps": [
            {"id": "write", "target": "TextEdit:fixture1", "effect_id": "set_body"},
            {"id": "save", "target": "Notes:fixture2", "effect_id": "copy_body"},
        ]},
        "stop_before_review": {"outcome": "stopped", "steps": []},
    }
    attempts = []
    session = uuid4().hex
    for iteration in range(1, rounds + 1):
        for scenario, case in workload.items():
            start = monotonic_ns()
            def now_ms() -> float:
                return (monotonic_ns() - start) / 1_000_000

            editor = {"TextEdit:fixture1": "", "Notes:fixture2": ""}
            receipt = {
                "id": f"{session}:{scenario}:{iteration}", "scenario": scenario, "started_ms": 0,
                "steps": [], "outcome": "uncertain",
            }

            def execute(step: WorkflowStep) -> tuple[bool, str]:
                target = step.params["target"]
                effect = step.params["effect_id"]
                dispatch = {"target": target, "effect_id": effect, "dispatched_ms": now_ms()}
                editor[target] = "Canopy test" if step.step_id == "write" else editor["TextEdit:fixture1"]
                # Read the receiving document state independently of the input payload.
                matched = editor[target] == "Canopy test"
                readback = {"target": target, "effect_id": effect, "matched": matched, "verified_ms": now_ms()}
                receipt["steps"].append({"id": step.step_id, "dispatches": [dispatch], "readback": readback})
                return matched, "fixture editor readback"

            runner = WorkflowRunner(execute)
            if scenario == "stop_before_review":
                step = WorkflowStep("write", "Write", "type",
                                    {"target": "TextEdit:fixture1", "effect_id": "set_body"}, requires_confirm=True)
                steps = (step,)
            else:
                steps = tuple(WorkflowStep(s["id"], s["id"], "type", dict(s)) for s in case["steps"])
            workflow = WorkflowSpec(scenario, scenario, "", (), steps)
            status = runner.run(workflow, dry_run=False)
            # Receipt feedback becomes available to the fixture caller at this boundary.
            receipt["first_feedback_ms"] = now_ms()
            if scenario == "stop_before_review" and status.records and status.records[-1].status == "awaiting_confirm":
                receipt["stop_requested_ms"] = now_ms()
                runner.cancel(status)
                blocked = now_ms()
                try:
                    runner.approve_and_resume(status, step.step_id)
                except ValueError:
                    if not receipt["steps"] and not any(editor.values()):
                        receipt.update(outcome="stopped", dispatch_blocked_ms=blocked)
            elif status.succeeded:
                receipt["outcome"] = "complete"
            attempts.append(receipt)
    return {"schema": SCHEMA, "source": "offline_workflow", "clock_origin": "python.monotonic",
            "attempts": attempts}, workload


def read_json(path: Path) -> object:
    with path.open(encoding="utf-8") as source:
        return json.load(source)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="operation", required=True)
    replay = commands.add_parser("replay", help="Score saved benchmark reports or projected step receipts")
    replay.add_argument("paths", nargs="+", type=Path)
    replay.add_argument("--workload", type=Path, help="Independent expected outcomes for projected step receipts")
    offline = commands.add_parser("offline", help="Benchmark deterministic in-memory workflows using WorkflowRunner")
    offline.add_argument("--rounds", type=int, default=5)
    offline.add_argument("--write-receipts", type=Path)
    offline.add_argument("--write-workload", type=Path)
    args = parser.parse_args(argv)
    try:
        if args.operation == "offline":
            if args.rounds < 1:
                raise ValueError("--rounds must be at least 1")
            document, workload = offline_workflows(args.rounds)
            summary = report(load_results(document, expected_workload(workload)))
            exports = [(path, value) for path, value in ((args.write_receipts, document), (args.write_workload, workload))
                       if path is not None]
            paths = [path.resolve() for path, _ in exports]
            if len(paths) != len(set(paths)) or any(path.exists() for path in paths):
                raise ValueError("exports require distinct new files")
            for path, value in exports:
                with path.open("x", encoding="utf-8") as output:
                    json.dump(value, output, indent=2, allow_nan=False)
                    output.write("\n")
        else:
            workload = expected_workload(read_json(args.workload)) if args.workload else None
            results = [row for path in args.paths for row in load_results(read_json(path), workload)]
            summary = report(results)
    except (ValueError, OSError) as error:
        print(f"Receipt benchmark: {error}", file=sys.stderr)
        return 2
    print(json.dumps(summary, indent=2, sort_keys=True, allow_nan=False))
    return 1 if summary["rejected"] else 0


if __name__ == "__main__":
    raise SystemExit(main())
