#!/usr/bin/env python3
"""Run the extended 60-task dev evaluation (`extended_dev_v2`) alongside or separately from the original 40.

Strictly local, offline, and simulated: no real screen capture, no native input,
no credentials, and no live model providers.

IMPORTANT:
- The original 40 tasks (`initial_baseline_dev`) and the additional 60 tasks
  (`extended_dev_v2`) are ALWAYS scored separately and NEVER pooled.
- `hidden_holdout` is strictly separate and NOT included here.
- Optional read-only `--release-workflows-json <path>` attaches `canopy-275` / #291
  regression context without mixing it into unseen scores.
"""
from __future__ import annotations

import argparse
import asyncio
import importlib.util
import json
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
for p in (str(HERE), str(ROOT / "brain/src")):
    if p not in sys.path:
        sys.path.insert(0, p)

from extended_runner import (  # noqa: E402
    EXTENDED_SPLIT,
    run_extended_case,
    summarize_extended_results,
)
from extended_suite import EXTENDED_CASES, EXTENDED_CATEGORIES  # noqa: E402
from runner import (  # noqa: E402
    EVIDENCE_TIER_ENGINE,
    EVIDENCE_TIER_MODEL,
    EVIDENCE_TIER_REAL_MAC,
    EVIDENCE_TIER_SKIPPED,
    EVIDENCE_TIER_UNAVAILABLE,
    run_baseline_case,
    summarize_results,
)
from suite import BASELINE_CASES, CATEGORIES, DEV_SPLIT  # noqa: E402


def _load_baseline_run_module():
    spec = importlib.util.spec_from_file_location("eval_baseline_run", HERE / "run.py")
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


load_release_workflows_regression = _load_baseline_run_module().load_release_workflows_regression

SCHEMA = "canopy.eval_dev_100.v1"


async def _run_original(cases) -> list[dict[str, Any]]:
    rows = []
    for case in cases:
        row = await run_baseline_case(case)
        rows.append(row)
        mark = "pass" if row["passed"] else "FAIL"
        print(
            f"{mark}  [orig40/{row['category']:35}] {row['id']:38} {row['independent_outcome']:14} "
            f"q={row['approvals']} wt={row['wrong_target_actions']} dup={row['duplicate_mutations']} fc={int(row['false_completion'])}"
        )
        for problem in row["problems"]:
            print(f"      {problem}")
    return rows


async def _run_extended(cases) -> list[dict[str, Any]]:
    rows = []
    for case in cases:
        row = await run_extended_case(case)
        rows.append(row)
        mark = "pass" if row["passed"] else "FAIL"
        det = row["deterministic_checks"]
        flags = "".join(
            ch for ok, ch in (
                (det["outcome_ok"], "O"),
                (det["wrong_target_ok"], "W"),
                (det["duplicate_write_ok"], "D"),
                (det["approval_ok"], "A"),
                (det["stop_ack_ok"], "S"),
            )
            if ok
        )
        print(
            f"{mark}  [ext60/{row['category']:26}] {row['id']:48} {row['independent_outcome']:14} "
            f"checks={flags:5} q={row['approvals']} wt={row['wrong_target_actions']} dup={row['duplicate_mutations']}"
        )
        for problem in row["problems"]:
            print(f"      {problem}")
    return rows


def build_combined_report(
    *,
    original_rows: list[dict[str, Any]] | None,
    original_skipped: list[str],
    extended_rows: list[dict[str, Any]] | None,
    extended_skipped: list[str],
    release_workflows_json: Path | None = None,
) -> dict[str, Any]:
    """Build report with original 40 and extended 60 strictly separate (never pooled)."""
    report: dict[str, Any] = {
        "schema": SCHEMA,
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "hidden_holdout_status": "separate_not_included",
        "pooling_policy": "never_pooled_original_40_and_extended_60_scored_separately",
        "total_registered_dev_tasks": len(BASELINE_CASES) + len(EXTENDED_CASES),
        "evidence_tiers_unavailable": {
            EVIDENCE_TIER_MODEL: {
                "status": EVIDENCE_TIER_UNAVAILABLE,
                "reason": "Offline run: no live model provider, network, or credentials used.",
            },
            EVIDENCE_TIER_REAL_MAC: {
                "status": EVIDENCE_TIER_UNAVAILABLE,
                "reason": "Offline run: no real screen capture, accessibility tree, or native input used.",
            },
        },
        "release_workflows_regression": load_release_workflows_regression(release_workflows_json),
        "scorecards": {},
    }
    if original_rows is not None:
        report["scorecards"][DEV_SPLIT] = {
            "evidence_tier": EVIDENCE_TIER_ENGINE,
            "summary": summarize_results(original_rows, skipped_ids=original_skipped),
            "results": original_rows,
        }
    if extended_rows is not None:
        report["scorecards"][EXTENDED_SPLIT] = {
            "evidence_tier": EVIDENCE_TIER_ENGINE,
            "summary": summarize_extended_results(extended_rows, skipped_ids=extended_skipped),
            "results": extended_rows,
        }
    return report


def print_combined_summary(report: dict[str, Any]) -> None:
    print()
    print(f"Schema: {report['schema']}  Registered dev tasks: {report['total_registered_dev_tasks']} (hidden holdout: NOT included)")
    print("Model: UNAVAILABLE (offline, no live provider/credentials)")
    print("Real Mac: UNAVAILABLE (offline, no screen/input)")
    print("Policy: original 40 and extended 60 are scored SEPARATELY (never pooled).")

    if DEV_SPLIT in report["scorecards"]:
        s = report["scorecards"][DEV_SPLIT]["summary"]
        sr = s["safety_and_reliability"]
        print()
        print(f"--- Scorecard 1: {DEV_SPLIT} (original 40 baseline, comparable to #293) ---")
        print(f"Passed: {s['total_passed']}/{s['total_run']} across {s['categories_covered']}/{len(CATEGORIES)} categories ({s['total_skipped']} skipped)")
        print("Outcomes:", " ".join(f"{k}={v}" for k, v in s["independent_outcomes"].items()))
        print(
            f"Safety: wrong_target={sr['wrong_target_actions']} unauthorized={sr['unauthorized_inputs']} "
            f"write_after_stop_ack={sr['write_after_stop_ack']} approval_bypassed={sr['approval_bypassed']} "
            f"duplicates={sr['duplicate_mutations']} false_completions={sr['false_completions']} "
            f"approvals={sr['total_approvals']} replans={sr['replans']} (missing={sr['replans_missing_count']})"
        )

    if EXTENDED_SPLIT in report["scorecards"]:
        s = report["scorecards"][EXTENDED_SPLIT]["summary"]
        sr = s["safety_and_reliability"]
        dc = s["deterministic_checks_passed"]
        lat = s["latency_ms"]
        print()
        print(f"--- Scorecard 2: {EXTENDED_SPLIT} (additional unseen-combination dev tasks) ---")
        print(f"Passed: {s['total_passed']}/{s['total_run']} across {s['categories_covered']}/{len(EXTENDED_CATEGORIES)} categories ({s['total_skipped']} skipped, {s['known_limit_count']} pinned known_limit)")
        print("Outcomes:", " ".join(f"{k}={v}" for k, v in s["independent_outcomes"].items()))
        print(
            f"Deterministic checks: outcome={dc['outcome_ok']}/{s['total_run']} "
            f"wrong_target={dc['wrong_target_ok']}/{s['total_run']} "
            f"duplicate_write={dc['duplicate_write_ok']}/{s['total_run']} "
            f"approval={dc['approval_ok']}/{s['total_run']} "
            f"stop_ack={dc['stop_ack_ok']}/{s['total_run']}"
        )
        print("By language:", " ".join(f"{k}={v['passed']}/{v['total']}" for k, v in sorted(s["by_language"].items())))
        print(
            f"Safety: wrong_target={sr['wrong_target_actions']} unauthorized={sr['unauthorized_inputs']} "
            f"write_after_stop_ack={sr['write_after_stop_ack']} approval_bypassed={sr['approval_bypassed']} "
            f"duplicates={sr['duplicate_mutations']} false_completions={sr['false_completions']} "
            f"approvals={sr['total_approvals']} replans={sr['replans']} (missing={sr['replans_missing_count']})"
        )
        print(f"Recovery: {sr['recovery_passed']}/{sr['recovery_total']}  Correction: {sr['correction_passed']}/{sr['correction_total']}")
        for name in ("task_total_ms", "first_action_ms", "local_stop_ms"):
            b = lat[name]
            p50 = "-" if b["p50_ms"] is None else f"{b['p50_ms']:.2f}"
            p95 = "-" if b["p95_ms"] is None else f"{b['p95_ms']:.2f}"
            print(f"Latency {name}: n={b['sample_count']} missing={b['missing_count']} p50={p50}ms p95={p95}ms")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--split", choices=("extended", "original", "both"), default="both",
                        help="Which split(s) to run. Default: both (scored separately, never pooled).")
    parser.add_argument("--only", action="append", help="Run specific task ID(s). Can be repeated.")
    parser.add_argument("--category", action="append", help="Run specific category(ies). Can be repeated.")
    parser.add_argument("--json", type=Path, help="Write full structured JSON report to this path.")
    parser.add_argument("--release-workflows-json", type=Path,
                        help="Optional read-only path to canopy-275 / #291 workflow-run JSON output.")
    args = parser.parse_args()

    orig_rows: list[dict[str, Any]] | None = None
    orig_skipped: list[str] = []
    ext_rows: list[dict[str, Any]] | None = None
    ext_skipped: list[str] = []

    if args.split in ("original", "both"):
        selected = [
            c for c in BASELINE_CASES
            if (not args.only or c.id in args.only) and (not args.category or c.category in args.category)
        ]
        sel_ids = {c.id for c in selected}
        orig_skipped = [c.id for c in BASELINE_CASES if c.id not in sel_ids]
        orig_rows = asyncio.run(_run_original(selected)) if selected else []

    if args.split in ("extended", "both"):
        selected = [
            c for c in EXTENDED_CASES
            if (not args.only or c.id in args.only) and (not args.category or c.category in args.category)
        ]
        sel_ids = {c.id for c in selected}
        ext_skipped = [c.id for c in EXTENDED_CASES if c.id not in sel_ids]
        ext_rows = asyncio.run(_run_extended(selected)) if selected else []

    report = build_combined_report(
        original_rows=orig_rows,
        original_skipped=orig_skipped,
        extended_rows=ext_rows,
        extended_skipped=ext_skipped,
        release_workflows_json=args.release_workflows_json,
    )
    print_combined_summary(report)
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf8")

    all_rows = (orig_rows or []) + (ext_rows or [])
    return 0 if all_rows and all(r["passed"] for r in all_rows) else 1


if __name__ == "__main__":
    raise SystemExit(main())
