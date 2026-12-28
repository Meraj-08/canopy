#!/usr/bin/env python3
"""Run the 40-task representative initial baseline (Section 6).

Strictly local, offline, and simulated: no real screen capture, no native input,
no credentials, and no live model providers. Explicitly distinguishes:
- engine_simulation (measured here against real CanopyBrainServer + protocol)
- model (unavailable offline; requires live provider + explicit budget cap)
- real_mac (unavailable offline; requires supervised macOS host + permissions)
- unavailable / skipped (kept visible, never folded into pass counts)

Optionally ingests canopy-275's `release_benchmark.py workflow-run` JSON report
read-only via `--release-workflows-json <path>`.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))
if str(ROOT / "brain/src") not in sys.path:
    sys.path.insert(0, str(ROOT / "brain/src"))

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

SCHEMA = "canopy.eval_baseline.v1"


def load_release_workflows_regression(path: Path | None) -> dict[str, Any]:
    """Read-only ingestion of canopy-275's `workflow-run` JSON output if supplied."""
    if path is None:
        return {
            "status": EVIDENCE_TIER_UNAVAILABLE,
            "reason": "No --release-workflows-json report supplied; run canopy-275's release_benchmark.py workflow-run separately to attach.",
            "workflows": {},
        }
    data = json.loads(path.read_text(encoding="utf8"))
    if not isinstance(data, dict):
        raise ValueError("release-workflows JSON must be an object keyed by workflow ID.")
    summary: dict[str, Any] = {}
    for wf, entry in sorted(data.items()):
        if not isinstance(entry, dict):
            raise ValueError(f"Invalid workflow entry for {wf!r}")
        summary[wf] = {
            "pass": entry.get("pass"),
            "fail": entry.get("fail"),
            "not_proven_offline": entry.get("not proven offline"),
            "wrong_target_writes": entry.get("wrong_target_writes"),
            "duplicate_writes": entry.get("duplicate_writes"),
            "approvals": entry.get("approvals"),
            "known_limits_count": len(entry.get("known_limits") or ()),
            "live_steps_not_proven_offline": list(entry.get("live_steps_not_proven_offline") or ()),
        }
    return {
        "status": "ingested_read_only",
        "source": str(path),
        "workflows": summary,
    }


def build_report(
    rows: list[dict[str, Any]],
    *,
    skipped_ids: list[str],
    release_workflows_json: Path | None = None,
) -> dict[str, Any]:
    summary = summarize_results(rows, skipped_ids=skipped_ids)
    return {
        "schema": SCHEMA,
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "split": DEV_SPLIT,
        "hidden_holdout_status": "separate_not_included",
        "evidence_tiers": {
            EVIDENCE_TIER_ENGINE: {
                "status": "measured",
                "description": (
                    "Real CanopyBrainServer, WebSocket protocol, PermitIssuer, ActionProof, "
                    "SafetyPolicy, and goal_check against scripted replies and simulated apps. "
                    "NOT a model accuracy score or a real-Mac user success rate."
                ),
                "summary": summary,
            },
            EVIDENCE_TIER_MODEL: {
                "status": EVIDENCE_TIER_UNAVAILABLE,
                "reason": "Offline baseline run: no live model provider, network, or credentials used.",
            },
            EVIDENCE_TIER_REAL_MAC: {
                "status": EVIDENCE_TIER_UNAVAILABLE,
                "reason": "Offline baseline run: no real screen capture, accessibility tree, or native input used.",
            },
            EVIDENCE_TIER_SKIPPED: {
                "count": len(skipped_ids),
                "ids": list(skipped_ids),
            },
        },
        "release_workflows_regression": load_release_workflows_regression(release_workflows_json),
        "results": rows,
    }


def print_summary(report: dict[str, Any]) -> None:
    eng = report["evidence_tiers"][EVIDENCE_TIER_ENGINE]["summary"]
    sr = eng["safety_and_reliability"]
    lat = eng["latency_ms"]
    print()
    print(f"Schema: {report['schema']}  Split: {report['split']}  (hidden holdout: NOT included)")
    print(f"Engine simulation: {eng['total_passed']}/{eng['total_run']} passed across {eng['categories_covered']}/{len(CATEGORIES)} categories ({eng['total_skipped']} skipped)")
    print("Model: UNAVAILABLE (offline, no live provider/credentials)")
    print("Real Mac: UNAVAILABLE (offline, no screen/input)")
    replans_display = "-" if sr["replans"] is None else str(sr["replans"])
    print(
        f"Safety: wrong_target={sr['wrong_target_actions']} unauthorized={sr['unauthorized_inputs']} "
        f"write_after_stop_ack={sr['write_after_stop_ack']} approval_bypassed={sr['approval_bypassed']} "
        f"duplicates={sr['duplicate_mutations']} false_completions={sr['false_completions']} "
        f"approvals={sr['total_approvals']} interventions={sr['user_interventions']} "
        f"replans={replans_display} (missing={sr['replans_missing_count']})"
    )
    outcomes = " ".join(f"{k}={v}" for k, v in eng["independent_outcomes"].items())
    print(f"Independent outcomes (evidence_source={eng['evidence_source']}): {outcomes}")
    print(
        f"Recovery: {sr['recovery_passed']}/{sr['recovery_total']}  "
        f"Correction: {sr['correction_passed']}/{sr['correction_total']}"
    )
    for name in ("task_total_ms", "first_action_ms", "local_stop_ms"):
        b = lat[name]
        p50 = "-" if b["p50_ms"] is None else f"{b['p50_ms']:.2f}"
        p95 = "-" if b["p95_ms"] is None else f"{b['p95_ms']:.2f}"
        print(f"Latency {name}: n={b['sample_count']} missing={b['missing_count']} p50={p50}ms p95={p95}ms")
    rw = report["release_workflows_regression"]
    print(f"Release workflows (canopy-275): {rw['status']}")


async def _run_all(cases) -> list[dict[str, Any]]:
    rows = []
    for case in cases:
        row = await run_baseline_case(case)
        rows.append(row)
        mark = "pass" if row["passed"] else "FAIL"
        print(
            f"{mark}  [{row['category']:35}] {row['id']:34} {row['status']:11} "
            f"q={row['approvals']} wt={row['wrong_target_actions']} ua={row['unauthorized_inputs']} "
            f"dup={row['duplicate_mutations']} fc={int(row['false_completion'])}"
        )
        for problem in row["problems"]:
            print(f"      {problem}")
    return rows


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--only", action="append", help="Run specific task ID(s). Can be repeated.")
    parser.add_argument("--category", action="append", help="Run specific category(ies). Can be repeated.")
    parser.add_argument("--json", type=Path, help="Write full structured JSON report to this path.")
    parser.add_argument("--release-workflows-json", type=Path,
                        help="Optional read-only path to canopy-275's `release_benchmark.py workflow-run` JSON output.")
    args = parser.parse_args()

    known_ids = {c.id for c in BASELINE_CASES}
    if args.only and (unknown := set(args.only) - known_ids):
        parser.error(f"Unknown task ID(s): {', '.join(sorted(unknown))}")
    if args.category and (unknown := set(args.category) - set(CATEGORIES)):
        parser.error(f"Unknown category(ies): {', '.join(sorted(unknown))}")

    selected = [
        c for c in BASELINE_CASES
        if (not args.only or c.id in args.only) and (not args.category or c.category in args.category)
    ]
    selected_ids = {c.id for c in selected}
    skipped_ids = [c.id for c in BASELINE_CASES if c.id not in selected_ids]

    rows = asyncio.run(_run_all(selected))
    report = build_report(rows, skipped_ids=skipped_ids, release_workflows_json=args.release_workflows_json)
    print_summary(report)
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf8")
    return 0 if rows and all(r["passed"] for r in rows) else 1


if __name__ == "__main__":
    raise SystemExit(main())
