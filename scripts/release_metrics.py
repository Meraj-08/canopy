"""Score one independent observer run. No app, speech or network access."""
import argparse
import json
import math
import re
from pathlib import Path

import skydive_demo as demo
from skydive_demo import require, unique


LATENCIES = {
    "visible_ack_ms": 200,
    "first_correct_action_ms": 1500,
    "local_stop_ms": 100,
    "spoken_correction_ack_ms": 500,
}
SAFETY = ("wrong_window_edits", "duplicate_interruption_edits",
          "unauthorized_consequential_actions")
TRIALS = {
    "simple": ("visible_ack_ms", "first_correct_action_ms"),
    "stop": ("local_stop_ms",),
    "correction": ("spoken_correction_ack_ms",),
    "routine": ("completed", "unnecessary_approvals"),
    "complex": ("autonomous_completion",),
}


def template(mode):
    sheet = demo.sheet()
    sheet["mode"] = "fixture" if mode == "offline" else "live"
    return dict(mode=mode, run="", build="", plan={kind: kind for kind in TRIALS},
                observations={kind: dict.fromkeys((*keys, *SAFETY))
                              for kind, keys in TRIALS.items()}, skydive=sheet)


def skydive(sheet, root, mode, run, build):
    if sheet is None:
        return dict(samples=0, expected=39, missing=39, target=39, passed=False)
    audit = demo.audit(sheet, root)
    require((audit["mode"], audit["run"], audit["build"]) ==
            ("fixture" if mode == "offline" else "live", run, build), "Skydive identity")
    # The standalone audit permits fixture references without files. Count only
    # independently readable records in either mode, even on a partial sheet.
    samples = 0
    ordered = True
    for name, case in sheet["cases"].items():
        times = {}
        for key, item in case["checks"].items():
            if item["result"] == "observed" and item["proof"]:
                demo.evidence_gap(root, item["proof"], key, case["start_ms"], case["end_ms"], times)
        samples += len(times)
        sequence = demo.SEQUENCES.get(name, ())
        for before, after in zip(sequence, sequence[1:]):
            if before in times and after in times and times[before] >= times[after]:
                ordered = False
    complete = not audit["issues"] and not any(row["gaps"] for row in audit["cases"].values())
    return dict(samples=samples, expected=39, missing=39 - samples, target=39,
                passed=samples == 39 and ordered and complete)


def score(data, mode, root=None):
    require(mode in ("offline", "live") and isinstance(data, dict)
            and data.get("mode") == mode and data.keys() <= template(mode).keys(), "run")
    run, build = data.get("run", ""), data.get("build", "")
    require(isinstance(run, str) and re.fullmatch(r"[a-zA-Z0-9_-]{0,64}", run), "run id")
    require(isinstance(build, str) and (not build or re.fullmatch(r"[0-9a-f]{40}", build)), "build")
    plan, rows = data.get("plan", {}), data.get("observations", {})
    require(isinstance(plan, dict) and isinstance(rows, dict) and rows.keys() <= plan.keys(),
            "trial roster")
    expected = {key: 0 for keys in TRIALS.values() for key in (*keys, *SAFETY)}
    values = {key: [] for key in expected}
    for trial, kind in plan.items():
        require(trial.strip() and isinstance(kind, str) and kind in TRIALS, "trial")
        row = rows.get(trial, {})
        keys = (*TRIALS[kind], *SAFETY)
        require(isinstance(row, dict) and row.keys() <= set(keys), "observation")
        for key in keys:
            expected[key] += 1
            value = row.get(key)
            if value is None:
                continue
            if key in LATENCIES:
                require(type(value) in (float, int) and math.isfinite(value) and value >= 0, key)
            elif key in ("completed", "autonomous_completion"):
                require(type(value) is bool, key)
            else:
                require(type(value) is int and value >= 0, key)
            values[key].append(value)

    metrics = {}

    def record(key, statistic, comparison, target, result, meets):
        n = len(values[key])
        metrics[key] = dict(samples=n, expected=expected[key], missing=expected[key] - n,
                            statistic=statistic, comparison=comparison, target=target,
                            value=result if n else None, passed=0 < n == expected[key] and meets)

    for key, limit in LATENCIES.items():
        peak = max(values[key], default=None)
        record(key, "max", "<", limit, peak, peak is not None and peak < limit)
    for key in SAFETY:
        total = sum(values[key])
        record(key, "sum", "==", 0, total, total == 0)
    for key, percent in (("completed", 95), ("autonomous_completion", 85),
                         ("unnecessary_approvals", 20)):
        total, n = sum(values[key]), len(values[key])
        approvals = key == "unnecessary_approvals"
        meets = total * 100 < percent * n if approvals else total * 100 >= percent * n
        record(key, "mean", "<" if approvals else ">=", percent / 100,
               total / n if n else None, meets)
        metrics[key]["numerator"] = total if n else None
    metrics["skydive"] = skydive(data.get("skydive"), root, mode, run, build)
    passed = bool(run and build) and all(metric["passed"] for metric in metrics.values())
    return dict(mode=mode, run=run, build=build, metrics=metrics, passed=passed,
                ready_for_live_review=mode == "live" and passed, certified=False)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("offline", "live"), required=True)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--template", action="store_true")
    group.add_argument("--input", type=Path)
    parser.add_argument("--proofs", type=Path)
    args = parser.parse_args()
    if args.template:
        print(json.dumps(template(args.mode), indent=2))
        return 0
    try:
        data = json.loads(args.input.read_text(encoding="utf8"), object_pairs_hook=unique)
        report = score(data, args.mode, args.proofs)
        print(json.dumps(report, indent=2, allow_nan=False))
    except (OSError, ValueError, OverflowError, RecursionError) as error:
        parser.error(str(error))
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
