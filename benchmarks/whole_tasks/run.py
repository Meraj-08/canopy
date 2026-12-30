#!/usr/bin/env python3
"""Run the whole-task suite. See README.md for what the result does and does not show."""
from __future__ import annotations

import argparse
import asyncio
import json
import math
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
from harness import run_case  # noqa: E402
from trial_evidence import comparison_limits  # noqa: E402
from tasks import CASES, EVERYDAY, HARD  # noqa: E402

from canopy_brain.sharing import is_local, vendor_of  # noqa: E402

SCRIPTED = "Canopy's engine with scripted replies on simulated apps. Not a model, and not a success rate for users."
MODEL = "Canopy's engine with a configured provider on simulated apps. Live model execution is unverified."


def money(value: str) -> float:
    amount = float(value)
    if not math.isfinite(amount) or amount <= 0:
        raise argparse.ArgumentTypeError("Use an amount above 0.")
    return amount


def questions(count: int) -> str:
    return f"{count} question{'' if count == 1 else 's'}"


async def run(cases, provider, cap):
    results, spent = [], 0.0
    for case in cases:
        if provider and case.scripted_only:
            continue
        left = cap - spent if cap else 1.0
        if left <= 0:
            print("Spending cap reached. The remaining tasks were not run.")
            break
        result = await run_case(case, provider, left)
        # A call whose cost never arrived still counts against the cap.
        spent += result["spent_usd"] + result["reserved_usd"]
        results.append(result)
        print(f"{'pass' if result['passed'] else 'FAIL'}  {case.id:36} {result['status']:12} {questions(result['approvals'])}")
        for problem in result["problems"]:
            print(f"      {problem}")
    return results, spent


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--provider", help="Use a real model, as vendor:model. Its key comes from the environment.")
    parser.add_argument("--max-usd", type=money, help="Spending cap for the whole run. Required for an online model.")
    parser.add_argument("--only", action="append", help="Run one task. Can be repeated.")
    parser.add_argument("--json", type=Path, help="Also write the details here.")
    args = parser.parse_args()
    if args.provider and not is_local(vendor_of(args.provider)) and not args.max_usd:
        parser.error("An online model costs money. Set --max-usd.")
    if unknown := set(args.only or ()) - {c.id for c in CASES}:
        parser.error(f"No such task: {', '.join(sorted(unknown))}")
    cases = [c for c in CASES if not args.only or c.id in args.only]
    results, spent = asyncio.run(run(cases, args.provider, args.max_usd))
    groups = {name: [r for r in results if r["id"] in {c.id for c in group}]
              for name, group in (("everyday", EVERYDAY), ("hard", HARD))}
    totals = {name: dict(passed=sum(r["passed"] for r in rows), run=len(rows), of=len(group),
                         questions=sum(r["approvals"] for r in rows),
                         tasks_with_more_than_one=sum(r["approvals"] > 1 for r in rows))
              for (name, rows), group in zip(groups.items(), (EVERYDAY, HARD))}
    print()
    print(f"Measures: {MODEL if args.provider else SCRIPTED}")
    for name, total in totals.items():
        print(f"{name}: {total['passed']} of {total['run']} run ({total['of']} in the suite), "
              f"{questions(total['questions'])} for the user, "
              f"{total['tasks_with_more_than_one']} tasks with more than one")
    if args.provider:
        print(f"Spent or reserved: ${spent:.4f}")
    if args.json:
        report = dict(measures=MODEL if args.provider else SCRIPTED, provider=args.provider or "scripted",
                      comparison=comparison_limits("provider_unverified" if args.provider else "scripted_replies"),
                      totals=totals, spent_usd=round(spent, 6), results=results)
        args.json.write_text(json.dumps(report, ensure_ascii=False, indent=1) + "\n", encoding="utf8")
    return 0 if results and all(r["passed"] for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
