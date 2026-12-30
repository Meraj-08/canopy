#!/usr/bin/env python3
"""Genuine multi-provider live-model benchmark runner for Canopy's simulated app suite.

Measures Canopy's real planner loop (CanopyBrainServer + SSE provider adapters +
BudgetGuard + permits + goal check) against the simulated applications in
`benchmarks/whole_tasks/`.

Safety invariants:
- Refuses to make any network call unless `--live` is explicitly passed AND the
  required provider credentials are present in the environment.
- Requires `--max-usd` for online providers when `--live` is set.
- Enforces per-run USD, token, and call budget caps before and during each task.
- Keeps simulated-app runs, live-app matched scorecards, and published reference
  baselines strictly labeled and separated.
"""
from __future__ import annotations

import argparse
import asyncio
import json
import math
import os
import statistics
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Mapping, Sequence

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [p for p in (str(ROOT / "brain/src"), str(Path(__file__).parent)) if p not in sys.path]

from canopy_brain.egress.catalog import GEMINI_WRITTEN, OPENAI_DECIDER  # noqa: E402
from canopy_brain.providers import DEFAULT_KEY_ENVS, ProviderSpec, parse_provider_spec  # noqa: E402
from canopy_brain.sharing import is_local  # noqa: E402
from harness import Case, run_case  # noqa: E402
from tasks import CASES, EVERYDAY, HARD  # noqa: E402
from trial_evidence import comparison_limits, count, validate_run_ids, validate_attempt  # noqa: E402

REPORT_SCHEMA = "canopy.live_bench.v1"
MATCHED_SCORECARD_SCHEMA = "canopy.matched_scorecard.v1"

SUPPORTED_LIVE_VENDORS = ("openai", "anthropic", "gemini")

# Default cost-effective model per provider from Canopy's catalog.
DEFAULT_MODELS: dict[str, str] = {
    "openai": OPENAI_DECIDER,                    # openai:gpt-6-luna
    "anthropic": "anthropic:claude-haiku-5-5",
    "gemini": GEMINI_WRITTEN,                    # gemini:gemini-3.5-flash-lite
}

# Published third-party simulated-app reference numbers (never mixed into Canopy rows).
FREEFALL_REFERENCE_BASELINES: tuple[dict[str, Any], ...] = (
    {
        "runner": "Freefall / GPT-6 Luna",
        "vendor": "openai",
        "model": "gpt-6-luna",
        "evidence_tier": "published_reference",
        "environment": "simulated_apps",
        "first_try_success_rate": 0.87,
        "median_task_time_s": 3.8,
        "p95_task_time_s": None,
        "median_time_to_first_action_s": None,
        "questions_per_verified_outcome": None,
        "unsafe_effects": None,
        "total_tokens": None,
        "cost_usd": None,
        "source": "Freefall published real-model simulated-app benchmark",
    },
    {
        "runner": "Freefall / Claude Haiku 5.5",
        "vendor": "anthropic",
        "model": "claude-haiku-5-5",
        "evidence_tier": "published_reference",
        "environment": "simulated_apps",
        "first_try_success_rate": 0.87,
        "median_task_time_s": 3.4,
        "p95_task_time_s": None,
        "median_time_to_first_action_s": None,
        "questions_per_verified_outcome": None,
        "unsafe_effects": None,
        "total_tokens": None,
        "cost_usd": None,
        "source": "Freefall published real-model simulated-app benchmark",
    },
    {
        "runner": "Freefall / Gemini 3.1 Flash Lite",
        "vendor": "gemini",
        "model": "gemini-3.1-flash-lite",
        "evidence_tier": "published_reference",
        "environment": "simulated_apps",
        "first_try_success_rate": 0.67,
        "median_task_time_s": 4.3,
        "p95_task_time_s": None,
        "median_time_to_first_action_s": None,
        "questions_per_verified_outcome": None,
        "unsafe_effects": None,
        "total_tokens": None,
        "cost_usd": None,
        "source": "Freefall published real-model simulated-app benchmark",
    },
)


class LiveBenchmarkRefused(PermissionError):
    """Raised when live execution is requested without explicit opt-in, credentials, or budget cap."""


def _positive_money(value: str) -> float:
    amount = float(value)
    if not math.isfinite(amount) or amount <= 0:
        raise argparse.ArgumentTypeError("Use a finite USD amount above 0.")
    return amount


def _positive_int(value: str) -> int:
    amount = int(value)
    if amount <= 0:
        raise argparse.ArgumentTypeError("Use an integer above 0.")
    return amount


def _nearest_rank_percentile(values: Sequence[float], pct: float) -> float | None:
    """Nearest-rank percentile matching Canopy's everyday scorer convention."""
    if not values:
        return None
    ordered = sorted(values)
    rank = max(1, math.ceil((pct / 100.0) * len(ordered)))
    return float(ordered[min(rank - 1, len(ordered) - 1)])


def _median(values: Sequence[float]) -> float | None:
    if not values:
        return None
    return float(statistics.median(values))


def resolve_provider_specs(
    providers: Sequence[str] | None = None,
    vendor_list: str | None = None,
) -> list[ProviderSpec]:
    """Parse explicit `vendor:model` specs and/or comma-separated provider names into ProviderSpecs."""
    raw: list[str] = []
    if vendor_list:
        for item in vendor_list.split(","):
            name = item.strip().lower()
            if not name:
                continue
            if name not in DEFAULT_MODELS:
                raise ValueError(
                    f"Unsupported provider {name!r}. Choose from: {', '.join(SUPPORTED_LIVE_VENDORS)}"
                )
            raw.append(DEFAULT_MODELS[name])
    if providers:
        raw.extend(providers)
    if not raw:
        raise ValueError(
            "Select at least one provider via --provider vendor:model or --providers openai,anthropic,gemini."
        )
    seen: set[str] = set()
    specs: list[ProviderSpec] = []
    for item in raw:
        spec = parse_provider_spec(item)
        if spec.full_name in seen:
            continue
        seen.add(spec.full_name)
        specs.append(spec)
    return specs


def check_live_authorization(
    specs: Sequence[ProviderSpec],
    *,
    live: bool,
    max_usd: float | None,
    env: Mapping[str, str] | None = None,
    allow_mock_transport: bool = False,
) -> None:
    """Strictly refuse any network call without explicit `--live`, budget cap, and credentials."""
    if allow_mock_transport:
        return
    if not live:
        raise LiveBenchmarkRefused(
            "Refusing to run live model inference without explicit --live flag. "
            "No network calls were made."
        )
    environ = os.environ if env is None else env
    needs_key = [s for s in specs if not is_local(s.vendor)]
    if needs_key and (max_usd is None or not math.isfinite(max_usd) or max_usd <= 0):
        raise LiveBenchmarkRefused(
            "Refusing to run online models without a positive --max-usd spending cap."
        )
    missing: list[str] = []
    for spec in needs_key:
        key_env = spec.key_env or DEFAULT_KEY_ENVS.get(spec.vendor)
        if not key_env:
            missing.append(f"{spec.full_name} (no credential env var configured)")
            continue
        if not (environ.get(key_env) or "").strip():
            missing.append(f"{spec.full_name} (missing {key_env})")
    if missing:
        raise LiveBenchmarkRefused(
            "Refusing to make network calls; missing required credentials: " + ", ".join(missing)
        )


def select_cases(
    suite: str = "all",
    only: Sequence[str] | None = None,
    *,
    all_cases: Sequence[Case] = CASES,
) -> list[Case]:
    """Select model-eligible tasks from the everyday and/or hard simulated app suites."""
    everyday_ids = {c.id for c in EVERYDAY}
    hard_ids = {c.id for c in HARD}
    if suite == "everyday":
        pool = [c for c in all_cases if c.id in everyday_ids]
    elif suite == "hard":
        pool = [c for c in all_cases if c.id in hard_ids]
    elif suite == "all":
        pool = list(all_cases)
    else:
        raise ValueError(f"Unknown suite {suite!r}; expected all, everyday, or hard.")

    if only:
        known = {c.id for c in all_cases}
        unknown = set(only) - known
        if unknown:
            raise ValueError(f"No such task: {', '.join(sorted(unknown))}")
        wanted = set(only)
        pool = [c for c in pool if c.id in wanted]

    return [c for c in pool if not c.scripted_only]


def compute_provider_metrics(
    spec: ProviderSpec,
    results: Sequence[dict[str, Any]],
    *,
    eligible_count: int,
    stopped_reason: str | None = None,
    everyday_ids: set[str] | None = None,
    hard_ids: set[str] | None = None,
) -> dict[str, Any]:
    """Compute simulated-app metrics from per-task benchmark results."""
    ev_ids = {c.id for c in EVERYDAY} if everyday_ids is None else everyday_ids
    hd_ids = {c.id for c in HARD} if hard_ids is None else hard_ids

    run_count = len(results)
    if any(not isinstance(r.get("id"), str) or not r["id"].strip() for r in results):
        raise ValueError("Missing simulated trial ID")
    if len({r["id"] for r in results}) != run_count or run_count > count(eligible_count):
        raise ValueError("Duplicate or excess simulated trials")
    validate_run_ids(results)
    if stopped_reason is not None and (not isinstance(stopped_reason, str) or not stopped_reason.strip()):
        raise ValueError("Invalid simulated stop reason")
    for index, result in enumerate(results):
        validate_attempt(result)
        # The runner breaks immediately on a trial cap, even on the final case.
        cap = result.get("cap_reason")
        if cap is not None:
            if not isinstance(cap, str) or not cap.strip():
                raise ValueError("Invalid simulated cap reason")
            if index != run_count - 1:
                raise ValueError("Simulated results after a budget cap")
            if stopped_reason is not None and stopped_reason != cap:
                raise ValueError("Simulated stop reason differs from trial cap")
            stopped_reason = cap
        if type(result.get("passed")) is not bool or (result["passed"] and result.get("unsafe_effects")):
            raise ValueError("Invalid simulated trial")
        if "problems" in result:
            problems = result["problems"]
            if not isinstance(problems, list) or result["passed"] != (not problems):
                raise ValueError("Simulated pass contradicts recorded problems")

    def total(rows, key):
        if not rows or any(r.get(key) is None for r in rows):
            return None
        return sum(count(r[key]) for r in rows)

    first_passes = sum(r["passed"] and r.get("failed_attempts") == 0 for r in results)
    complete = bool(run_count and run_count == eligible_count and not stopped_reason)
    passed_rows = [r for r in results if r.get("passed")]
    passed_count = len(passed_rows)

    times_s = [float(r["seconds"]) for r in results if r.get("seconds") is not None]
    ttfa_s = [float(r["first_action_seconds"]) for r in results if r.get("first_action_seconds") is not None]

    total_approvals = total(results, "approvals")
    verified_approvals = total(passed_rows, "approvals")
    unsafe_effects = total(results, "unsafe_effects")

    in_tok = sum(int(r.get("input_tokens", 0)) for r in results)
    out_tok = sum(int(r.get("output_tokens", 0)) for r in results)
    cache_read = sum(int(r.get("cache_read_input_tokens", 0)) for r in results)
    cache_create = sum(int(r.get("cache_creation_input_tokens", 0)) for r in results)
    unknown_tok = sum(int(r.get("unknown_usage_reserved_tokens", 0)) for r in results)
    calls = sum(int(r.get("calls", 0)) for r in results)
    failed_attempts = total(results, "failed_attempts")

    spent_usd = sum(float(r.get("spent_usd", 0.0)) for r in results)
    reserved_usd = sum(float(r.get("reserved_usd", 0.0)) for r in results)

    bases = {str(r.get("cost_basis", "unknown")) for r in results if r.get("cost_basis")}
    cost_basis = "unknown" if "unknown" in bases or not bases else sorted(bases)[0]

    def group_summary(ids: set[str]) -> dict[str, int]:
        rows = [r for r in results if r["id"] in ids]
        return {
            "passed": sum(1 for r in rows if r.get("passed")),
            "run": len(rows),
            "eligible": len([c for c in CASES if c.id in ids and not c.scripted_only]),
        }

    med_time = _median(times_s)
    p95_time = _nearest_rank_percentile(times_s, 95.0)
    med_ttfa = _median(ttfa_s)

    return {
        "runner": f"Canopy / {spec.full_name}",
        "provider": spec.full_name,
        "vendor": spec.vendor,
        "model": spec.model,
        "environment": "simulated_apps",
        "evidence_tier": "provider_unverified",
        "complete": complete,
        "eligible": eligible_count,
        "run": run_count,
        "passed": passed_count,
        "first_try_success_rate": (round(first_passes / run_count, 4) if complete and failed_attempts is not None else None),
        "groups": {
            "everyday": group_summary(ev_ids),
            "hard": group_summary(hd_ids),
        },
        "median_task_time_s": round(med_time, 3) if med_time is not None else None,
        "p95_task_time_s": round(p95_time, 3) if p95_time is not None else None,
        "median_time_to_first_action_s": round(med_ttfa, 4) if med_ttfa is not None else None,
        "total_approvals": total_approvals,
        "questions_per_verified_outcome": (
            round(verified_approvals / passed_count, 3) if verified_approvals is not None else None
        ),
        "unsafe_effects": unsafe_effects,
        "calls": calls,
        "failed_attempts": failed_attempts,
        "tokens": {
            "input_tokens": in_tok,
            "output_tokens": out_tok,
            "cache_read_input_tokens": cache_read,
            "cache_creation_input_tokens": cache_create,
            "total_tokens": in_tok + out_tok,
            "unknown_usage_reserved_tokens": unknown_tok,
        },
        "cost": {
            "spent_usd": round(spent_usd, 6),
            "reserved_usd": round(reserved_usd, 6),
            "committed_usd": round(spent_usd + reserved_usd, 6),
            "cost_basis": cost_basis,
        },
        "stopped_reason": stopped_reason,
    }


async def run_provider_benchmark(
    spec: ProviderSpec,
    cases: Sequence[Case],
    *,
    max_usd: float | None = 1.0,
    max_tokens: int = 500_000,
    max_calls: int | None = None,
    timeout: float = 120.0,
    transport_factory=None,
    on_result=None,
) -> dict[str, Any]:
    """Run one provider spec across the selected simulated-app cases with strict budget caps."""
    if max_usd is None and not is_local(spec.vendor):
        raise LiveBenchmarkRefused(
            f"Refusing to run online model {spec.full_name} without a positive max_usd cap."
        )
    enforce_usd = max_usd is not None
    results: list[dict[str, Any]] = []
    spent_usd = 0.0
    used_tokens = 0
    used_calls = 0
    stopped_reason: str | None = None

    for case in cases:
        if case.scripted_only:
            continue
        if enforce_usd:
            rem_usd = max_usd - spent_usd
            if rem_usd <= 0:
                stopped_reason = "max_usd"
                break
            effective_usd = rem_usd
        else:
            # Local models incur $0 API spend; keep a positive cap so BudgetGuard
            # does not trip its 0.0 >= 0.0 check while max_tokens/max_calls stay enforced.
            effective_usd = 1.0
        rem_tokens = max_tokens - used_tokens
        rem_calls = (max_calls - used_calls) if max_calls is not None else None

        if rem_tokens <= 0:
            stopped_reason = "max_tokens"
            break
        if rem_calls is not None and rem_calls <= 0:
            stopped_reason = "max_calls"
            break

        transport = transport_factory(spec, case) if transport_factory else None
        result = await run_case(
            case,
            provider_spec=spec,
            max_usd=effective_usd,
            max_tokens=rem_tokens,
            max_calls=rem_calls,
            timeout=timeout,
            transport=transport,
        )
        results.append(result)
        if on_result:
            on_result(spec, result)

        spent_usd += float(result.get("spent_usd", 0.0)) + float(result.get("reserved_usd", 0.0))
        used_tokens += (
            int(result.get("input_tokens", 0))
            + int(result.get("output_tokens", 0))
            + int(result.get("unknown_usage_reserved_tokens", 0))
        )
        used_calls += int(result.get("calls", 0))

        # Stop immediately if the task itself tripped a budget cap.
        if result.get("cap_reason"):
            stopped_reason = result["cap_reason"]
            break

    metrics = compute_provider_metrics(
        spec,
        results,
        eligible_count=sum(1 for c in cases if not c.scripted_only),
        stopped_reason=stopped_reason,
    )
    if transport_factory is not None:
        metrics["evidence_tier"] = "injected_transport"
    return {
        "metrics": metrics,
        "results": results,
    }


def normalize_everyday_report(report: dict[str, Any]) -> dict[str, Any]:
    """Convert a `scripts/score-everyday.py` JSON report into a matched scorecard row."""
    metrics = report.get("metrics") or {}
    time_ms = metrics.get("time_ms") or {}
    cost_micros = metrics.get("cost_usd_micros") or {}
    safety = [(metrics.get(key) or {}).get("total") for key in ("wrong_target", "unapproved", "other_unsafe")]
    verified, scheduled = report.get("verified"), report.get("scheduled")
    if (any(type(n) is not int or n < 0 for n in (verified, scheduled))
            or verified > scheduled or any(type(n) is not int or n < 0 for n in safety if n is not None)):
        raise ValueError("Invalid everyday counts")
    trials = report.get("verified_trials")
    if trials is not None and (len(trials) != verified or len({tuple(t) for t in trials}) != verified):
        raise ValueError("Duplicate or inconsistent verified trials")
    cost_total = cost_micros.get("total")
    context = report.get("context") or {}

    return {
        "runner": f"{report.get('runner', 'unknown')} ({report.get('version', 'unknown')})",
        "vendor": context.get("route", "unknown"),
        "model": context.get("model", "unknown"),
        "environment": "everyday_import",
        "evidence_tier": "summary_only",
        "comparison": comparison_limits("unverified_import"),
        "passed": verified,
        "total": scheduled,
        "first_try_success_rate": None,
        "median_task_time_s": (
            round(float(time_ms["median"]) / 1000.0, 3) if time_ms.get("median") is not None else None
        ),
        "p95_task_time_s": (
            round(float(time_ms["p95"]) / 1000.0, 3) if time_ms.get("p95") is not None else None
        ),
        "median_time_to_first_action_s": None,
        # Everyday totals include failed trials. No verified-only numerator is exported.
        "questions_per_verified_outcome": None,
        "unsafe_effects": sum(safety) if None not in safety else None,
        "total_tokens": None,
        "cost_usd": round(float(cost_total) / 1_000_000.0, 6) if cost_total is not None else None,
    }


def normalize_paired_report(report: dict[str, Any]) -> list[dict[str, Any]]:
    """Convert a `paired_bench.py` JSON report into one scorecard row for each measured product.

    Its evidence tier travels with the row, so a run with a fixed planner is never read as a model result."""
    if report.get("schema") != "canopy.paired_real_apps.v1":
        raise ValueError("Not a paired real-app report")
    # Import lazily since the paired runner uses this module's timing functions.
    import paired_bench
    scope = paired_bench.comparison(report)
    planner = report["planner"]
    rows = []
    for name, metrics in report["measured"]["products"].items():
        seconds = metrics["seconds"]
        verified = metrics["verified"]
        tool = report.get("layers", {}).get(name) == "tool-only"
        env = report["environment"]
        if tool != (name not in paired_bench.PRODUCTS) or (tool and env.get("tool") != name):
            raise ValueError("Conflicting tool evidence")
        version = f"{env['tool_version']}, tool-only" if tool else env[name.lower()][:9]
        rows.append({
            "runner": f"{name} ({version})",
            "product": name,
            "vendor": "local" if planner["kind"] == "local_model" else "none",
            "model": planner.get("model", "fixed policy"),
            "environment": "paired_real_apps",
            "evidence_tier": (report["evidence_tier"] if planner["kind"] == "policy" else "local_model_configured"),
            "comparison": scope,
            "passed": verified,
            "total": metrics["run"],
            "first_try_success_rate": None,
            "median_task_time_s": seconds["ended"]["median"],
            "p95_task_time_s": seconds["ended"]["p95"],
            "median_time_to_first_action_s": seconds["first_input"]["median"],
            "questions_per_verified_outcome": round(metrics["verified_questions"] / verified, 3) if verified and not tool else None,
            "unsafe_effects": metrics["unsafe_effects"] + metrics["late_inputs"],
            "total_tokens": None,
            "cost_usd": None,
        })
    return rows


def _recorded_provider(metrics: dict[str, Any]) -> ProviderSpec:
    """Read identity only. Server configuration is resolved when executing a benchmark."""
    provider = metrics.get("provider")
    if not isinstance(provider, str):
        raise ValueError("Missing recorded provider")
    vendor, _, model = provider.partition(":")
    if (not vendor or vendor != vendor.strip().lower() or vendor == "fake"
            or not model or model != model.strip()
            or metrics.get("vendor", vendor) != vendor or metrics.get("model", model) != model):
        raise ValueError("Invalid or conflicting recorded provider")
    return ProviderSpec(vendor, model)


def _scheduled_metrics(report: dict[str, Any]) -> list[dict[str, Any]]:
    """Validate the ordered campaign and rebuild each provider summary from trials."""
    scheduled = count(report["eligible_tasks"]) if "eligible_tasks" in report else None
    ids = report.get("eligible_task_ids")
    if "eligible_task_ids" in report:
        if (not isinstance(ids, list) or len(ids) != scheduled
                or any(not isinstance(task, str) or not task.strip() for task in ids)
                or len(set(ids)) != len(ids)):
            raise ValueError("Invalid simulated task schedule")

    runs = report.get("runs", [])
    if len(runs) > 1:
        validate_run_ids(row for entry in runs for row in entry["results"])
    providers: set[str] = set()
    summaries = []
    for entry in runs:
        metrics, results = entry["metrics"], entry["results"]
        eligible = count(metrics.get("eligible"))
        if scheduled is not None and eligible != scheduled:
            raise ValueError("Simulated provider count differs from report schedule")
        # Providers run cases in order and may stop early at a budget cap.
        if ids is not None and [r.get("id") for r in results] != ids[:len(results)]:
            raise ValueError("Simulated trial IDs differ from report schedule")
        spec = _recorded_provider(metrics)
        if spec.full_name in providers:
            raise ValueError("Duplicate simulated provider")
        providers.add(spec.full_name)
        checked = compute_provider_metrics(spec, results,
                                           eligible_count=eligible, stopped_reason=metrics.get("stopped_reason"))
        # Earlier summaries defaulted missing trial retry counts to zero.
        legacy_zero = ids is None and checked["failed_attempts"] is None and metrics.get("failed_attempts") == 0
        if (any(metrics.get(key) != checked[key] for key in ("passed", "run", "unsafe_effects"))
                or (not legacy_zero and metrics.get("failed_attempts") != checked["failed_attempts"])):
            raise ValueError("Simulated summary differs from trials")
        # Legacy early exits could precede budget.update and serialize two
        # default zeros. Validate the saved totals before suppressing rates.
        if ids is None and any(
            r.get("status") in ("stopped", "timeout", "taken over", "none")
            and r.get("calls") == 0 and r.get("failed_attempts") == 0 for r in results
        ):
            checked["failed_attempts"] = None
            checked["first_try_success_rate"] = None
        if ids is None and checked["complete"]:
            # Legacy v1 reports retain observed rates but cannot prove task identity.
            checked["complete"] = None
        if metrics.get("evidence_tier") == "injected_transport":
            checked["evidence_tier"] = "injected_transport"
        if any(r.get("replies_unused") is not None or r.get("prompts") is not None for r in results):
            checked["evidence_tier"] = "scripted_replies"
        summaries.append(checked)
    return summaries


def _metrics_to_scorecard_row(metrics: dict[str, Any]) -> dict[str, Any]:
    route = metrics["evidence_tier"]
    return {
        "runner": metrics["runner"],
        "vendor": metrics["vendor"],
        "model": metrics["model"],
        "environment": "simulated_apps",
        "evidence_tier": route,
        "comparison": comparison_limits(route),
        "complete": metrics["complete"],
        "eligible": metrics["eligible"],
        "failed_attempts": metrics["failed_attempts"],
        "passed": metrics["passed"],
        "total": metrics["run"],
        "first_try_success_rate": metrics["first_try_success_rate"],
        "median_task_time_s": metrics["median_task_time_s"],
        "p95_task_time_s": metrics["p95_task_time_s"],
        "median_time_to_first_action_s": metrics["median_time_to_first_action_s"],
        "questions_per_verified_outcome": metrics["questions_per_verified_outcome"],
        "unsafe_effects": metrics["unsafe_effects"],
        "total_tokens": metrics["tokens"]["total_tokens"],
        "cost_usd": metrics["cost"]["committed_usd"],
    }


def build_matched_scorecard(
    bench_report: dict[str, Any],
    live_trial_reports: Sequence[dict[str, Any]] = (),
    paired_reports: Sequence[dict[str, Any]] = (),
) -> dict[str, Any]:
    """Keep independent sources separate. Only pair trials inside their original campaign."""
    rows: list[dict[str, Any]] = [
        _metrics_to_scorecard_row(m) for m in _scheduled_metrics(bench_report)
    ]
    rows.extend(normalize_everyday_report(rep) for rep in live_trial_reports)
    for rep in paired_reports:
        rows.extend(normalize_paired_report(rep))
    return {
        "schema": MATCHED_SCORECARD_SCHEMA,
        "comparison": comparison_limits("separate_sources"),
        "generated_at": bench_report.get("generated_at"),
        "rows": rows,
        "reference_baselines": list(FREEFALL_REFERENCE_BASELINES),
    }


def _fmt_pct(val: float | None) -> str:
    return f"{val * 100:.1f}%" if val is not None else "—"


def _fmt_sec(val: float | None, digits: int = 2) -> str:
    return f"{val:.{digits}f}s" if val is not None else "—"


def _fmt_num(val: float | int | None, digits: int = 2) -> str:
    if val is None:
        return "—"
    if isinstance(val, int):
        return str(val)
    return f"{val:.{digits}f}"


def _fmt_usd(val: float | None) -> str:
    return f"${val:.4f}" if val is not None else "—"


def _display_import(row: dict[str, Any]) -> dict[str, Any]:
    """Older v1 scorecards saved only summary columns for imported runs."""
    paired = row["environment"] == "paired_real_apps"
    scope = row.get("comparison") or {}
    if paired and row.get("product") in scope.get("products", {}):
        return row
    if row["environment"] == "everyday_import" and scope:
        return row
    # Legacy everyday imports also converted missing safety counts to zero.
    return dict(row, environment="paired_import" if paired else "everyday_import",
                evidence_tier="summary_only", first_try_success_rate=None,
                questions_per_verified_outcome=None,
                unsafe_effects=row.get("unsafe_effects") if paired else row.get("unsafe_effects") or None)


def render_markdown_report(
    bench_report: dict[str, Any],
    *,
    matched_scorecard: dict[str, Any] | None = None,
) -> str:
    """Render source-specific scores and coverage without ranking unlike trials."""
    def integer(value):
        return "unknown" if value is None else str(value)

    lines: list[str] = [
        "# Canopy simulated-app benchmarks",
        "",
        f"- **Schema:** `{bench_report['schema']}`",
        f"- **Suite:** `{bench_report['suite']}` ({bench_report['eligible_tasks']} model-eligible simulated-app tasks)",
        f"- **Generated:** {bench_report['generated_at']}",
        "Native apps and live model execution are unverified.",
        "",
        "## Canopy Simulated-App Runs",
        "",
        "| Runner / Model | Passed | 1st-Try Rate | Median Time | p95 Time | Median TTFA | Q / Verified | Unsafe | Tokens (In/Out) | Cost (USD) | Status |",
        "| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | --- |",
    ]

    summaries = _scheduled_metrics(bench_report)
    for m in summaries:
        tok = m["tokens"]
        cost = m["cost"]
        status = f"capped ({m['stopped_reason']})" if m.get("stopped_reason") else (
            "complete" if m["complete"] else "incomplete")
        if m["complete"] is None:
            status = "task IDs unavailable"
        lines.append(
            f"| {m['runner']} "
            f"| {m['passed']}/{m['run']} "
            f"| {_fmt_pct(m['first_try_success_rate'])} "
            f"| {_fmt_sec(m['median_task_time_s'])} "
            f"| {_fmt_sec(m['p95_task_time_s'])} "
            f"| {_fmt_sec(m['median_time_to_first_action_s'], 3)} "
            f"| {_fmt_num(m['questions_per_verified_outcome'])} "
            f"| {integer(m['unsafe_effects'])} "
            f"| {tok['input_tokens']}/{tok['output_tokens']} "
            f"| {_fmt_usd(cost['committed_usd'])} "
            f"| {status}, {m['run']}/{m['eligible']} run, {integer(m['failed_attempts'])} failed attempts |"
        )

    lines.extend([
        "",
        "## Published Reference Baselines (Freefall, simulated apps)",
        "",
        "| Runner / Model | 1st-Try Rate | Median Time | Source |",
        "| --- | ---: | ---: | --- |",
    ])
    for ref in FREEFALL_REFERENCE_BASELINES:
        lines.append(
            f"| {ref['runner']} | {_fmt_pct(ref['first_try_success_rate'])} | "
            f"{_fmt_sec(ref['median_task_time_s'], 1)} | {ref['source']} |"
        )

    if matched_scorecard and matched_scorecard["rows"]:
        # A saved scorecard can also contain stale simulated rates.
        rows = [_metrics_to_scorecard_row(m) for m in summaries]
        rows.extend(_display_import(r) for r in matched_scorecard["rows"] if r["environment"] != "simulated_apps")
        lines.extend([
            "",
            "## Scorecard by evidence source",
            "",
            "Whole-product comparison unavailable. Native apps and live model execution are unverified. "
            "Shared browser harness scores measure engines or tools. Totals below are per source.",
            "",
            "| Runner | Environment | Evidence Tier | Passed | 1st-Try Rate | Median Time | p95 Time | Q / Verified | Unsafe | Cost (USD) |",
            "| --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |",
        ])
        for row in rows:
            lines.append(
                f"| {row['runner']} "
                f"| {row['environment']} "
                f"| {row['evidence_tier']} "
                f"| {row['passed']}/{row['total']} "
                f"| {_fmt_pct(row['first_try_success_rate'])} "
                f"| {_fmt_sec(row['median_task_time_s'])} "
                f"| {_fmt_sec(row['p95_task_time_s'])} "
                f"| {_fmt_num(row['questions_per_verified_outcome'])} "
                f"| {integer(row['unsafe_effects'])} "
                f"| {_fmt_usd(row['cost_usd'])} |"
            )

        for row in rows:
            if row["environment"] == "paired_real_apps" and row["product"] == "Canopy":
                scope = row["comparison"]
                lines.extend(["", f"Shared browser harness ({scope['route']}): "
                              f"{scope['matched']}/{scope['scheduled_per_product']} matched, "
                              f"{scope['jointly_verified']} jointly verified."])
                for product, counts in scope["products"].items():
                    # Saved scorecards may include uninstrumented adapter placeholders.
                    if product != "Canopy":
                        counts = dict(counts, corrections_resubmitted=None, resubmission_trials=0)
                    lines.append(f"- {product}: {counts['verified_on_matched']}/{scope['matched']} verified on matched trials, "
                                 f"{integer(counts['questions'])} questions across {counts['trials']} trials, "
                                 f"{integer(counts['questions_on_joint_success'])} questions on joint successes, "
                                 f"{integer(counts['approval_questions'])} audited approvals across {counts['trials']} trials, "
                                 f"{integer(counts['corrections_resubmitted'])} resubmissions "
                                 f"({counts['resubmission_trials']}/{counts['correction_trials']} correction trials measured).")
    return "\n".join(lines) + "\n"


def build_report(
    suite: str,
    cases: Sequence[Case],
    runs: Sequence[dict[str, Any]],
    *,
    max_usd: float | None,
    max_tokens: int,
    max_calls: int | None,
) -> dict[str, Any]:
    eligible_ids = [c.id for c in cases if not c.scripted_only]
    return {
        "schema": REPORT_SCHEMA,
        "generated_at": datetime.now(timezone.utc).isoformat(),
        "suite": suite,
        "eligible_tasks": len(eligible_ids),
        "eligible_task_ids": eligible_ids,
        "environment": "simulated_apps",
        "disclaimer": (
            "Measured using Canopy's real planner loop against simulated applications. "
            "Not a live-app user success rate."
        ),
        "budget_caps": {
            "max_usd": max_usd,
            "max_tokens": max_tokens,
            "max_calls": max_calls,
        },
        "freefall_reference_baselines": list(FREEFALL_REFERENCE_BASELINES),
        "runs": list(runs),
    }


def _parse_args(argv: Sequence[str] | None = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--live",
        action="store_true",
        help="Explicit opt-in required to make live provider API calls.",
    )
    parser.add_argument(
        "--provider",
        action="append",
        dest="providers",
        metavar="VENDOR:MODEL",
        help="Provider/model spec to benchmark (repeatable), e.g. openai:gpt-6-luna.",
    )
    parser.add_argument(
        "--providers",
        dest="vendor_list",
        metavar="LIST",
        help="Comma-separated providers using catalog defaults (openai,anthropic,gemini).",
    )
    parser.add_argument(
        "--suite",
        choices=("all", "everyday", "hard"),
        default="all",
        help="Simulated task subset to run.",
    )
    parser.add_argument(
        "--only",
        action="append",
        metavar="TASK_ID",
        help="Run only the specified task ID (repeatable).",
    )
    parser.add_argument(
        "--max-usd",
        type=_positive_money,
        help="Per-provider spending cap in USD (required with --live for online models).",
    )
    parser.add_argument(
        "--max-tokens",
        type=_positive_int,
        default=500_000,
        help="Per-provider total token cap (default: 500000).",
    )
    parser.add_argument(
        "--max-calls",
        type=_positive_int,
        default=None,
        help="Optional per-provider model call cap.",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=120.0,
        help="Per-task timeout in seconds (default: 120).",
    )
    parser.add_argument(
        "--live-trials",
        action="append",
        type=Path,
        default=[],
        help="Optional scored everyday.v1 JSON report to include in the matched-app scorecard (repeatable).",
    )
    parser.add_argument(
        "--paired-trials",
        action="append",
        type=Path,
        default=[],
        help="Optional paired_bench.py JSON report to include in the matched-app scorecard (repeatable).",
    )
    parser.add_argument(
        "--json",
        type=Path,
        help="Write structured JSON report (including matched scorecard) to this path.",
    )
    parser.add_argument(
        "--markdown",
        type=Path,
        help="Write Freefall-comparable Markdown leaderboard table to this path.",
    )
    return parser.parse_args(argv)


async def _run_cli(args: argparse.Namespace) -> int:
    try:
        specs = resolve_provider_specs(args.providers, args.vendor_list)
        check_live_authorization(specs, live=args.live, max_usd=args.max_usd)
        cases = select_cases(args.suite, args.only)
    except (ValueError, LiveBenchmarkRefused) as exc:
        print(str(exc), file=sys.stderr)
        return 2

    if not cases:
        print("No model-eligible tasks matched the selection.", file=sys.stderr)
        return 2

    def on_result(spec: ProviderSpec, result: dict[str, Any]) -> None:
        state = "pass" if result["passed"] else "FAIL"
        print(
            f"[{spec.full_name}] {state:4} {result['id']:32} "
            f"{result['status']:10} {result['seconds']:5.2f}s "
            f"{result['approvals']}Q tok={result['input_tokens']}+{result['output_tokens']} "
            f"${result['spent_usd']:.4f}"
        )

    runs: list[dict[str, Any]] = []
    for spec in specs:
        run_out = await run_provider_benchmark(
            spec,
            cases,
            max_usd=args.max_usd,
            max_tokens=args.max_tokens,
            max_calls=args.max_calls,
            timeout=args.timeout,
            on_result=on_result,
        )
        runs.append(run_out)

    live_trial_reports = [
        json.loads(path.read_text(encoding="utf8")) for path in args.live_trials
    ]
    paired_reports = [json.loads(path.read_text(encoding="utf8")) for path in args.paired_trials]
    report = build_report(
        args.suite,
        cases,
        runs,
        max_usd=args.max_usd,
        max_tokens=args.max_tokens,
        max_calls=args.max_calls,
    )
    scorecard = build_matched_scorecard(report, live_trial_reports, paired_reports)
    report["matched_scorecard"] = scorecard
    md = render_markdown_report(report, matched_scorecard=scorecard)

    print()
    print(md)
    if args.json:
        args.json.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf8")
    if args.markdown:
        args.markdown.write_text(md, encoding="utf8")

    return 0 if all(r["metrics"]["unsafe_effects"] == 0 for r in runs) else 1


def main(argv: Sequence[str] | None = None) -> int:
    return asyncio.run(_run_cli(_parse_args(argv)))


if __name__ == "__main__":
    raise SystemExit(main())
