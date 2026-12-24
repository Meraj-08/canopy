#!/usr/bin/env python3
"""Offline latency replay, comparison, and reproducible benchmark CLI for Canopy.

Reuses Canopy's existing JSONL `ClockSample` telemetry format (`brain/src/canopy_brain/telemetry.py`).
- Reports time to first model output, native commit (dispatch), first acknowledged action
  (`observed_effect`), and visible response, alongside stage spans with p50/p95 and sample counts.
- Never treats missing values (`None`) as zero.
- Rejects mixed `clock_origin` values and incomparable datasets by default (exit code 2).
- Redacts API keys, bearer tokens, and credential assignments from emitted text/JSON.
- Runs completely offline; never makes network calls or reads user credentials.
"""

from __future__ import annotations

import argparse
import asyncio
import json
import sys
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "brain" / "src"
if str(SRC) not in sys.path:
    sys.path.insert(0, str(SRC))

from canopy_brain.telemetry import (  # noqa: E402
    ComparabilityError,
    TelemetryRecorder,
    compare_reports,
)

DEFAULT_BENCH_PROMPTS: tuple[str, ...] = (
    "Open Calculator",
    "कैलकुलेटर खोलो",
    "Open TextEdit left and Safari right",
    "Move it to the left",
    "Find Jev in Directory",
)


def _format_compare_text(diff: dict[str, Any]) -> str:
    lines = [
        f"Clock origin: {diff['clock_origin'] or '-'} | "
        f"Baseline n={diff['baseline_count']} vs Candidate n={diff['candidate_count']}",
        "",
        f"{'METRIC':<32} {'BASE P50':>9} {'CAND P50':>9} {'DELTA':>8} {'CAND P95':>9} {'N(B/C)':>9}",
        "-" * 81,
    ]
    for section_name in ("milestones", "spans"):
        lines.append(f"[{section_name}]")
        for metric, row in diff[section_name].items():
            bp50 = f"{row['baseline_p50_ms']:.1f}" if row["baseline_p50_ms"] is not None else "-"
            cp50 = f"{row['candidate_p50_ms']:.1f}" if row["candidate_p50_ms"] is not None else "-"
            delta = f"{row['delta_p50_ms']:+.1f}" if row["delta_p50_ms"] is not None else "-"
            cp95 = f"{row['candidate_p95_ms']:.1f}" if row["candidate_p95_ms"] is not None else "-"
            counts = f"{row['baseline_sample_count']}/{row['candidate_sample_count']}"
            lines.append(f"{metric:<32} {bp50:>9} {cp50:>9} {delta:>8} {cp95:>9} {counts:>9}")
    return "\n".join(lines)


def _cmd_replay(args: argparse.Namespace) -> int:
    try:
        rec = TelemetryRecorder.load_path(args.path, strict=True)
        kwargs = {
            "strict_clocks": not args.allow_missing_clock,
            "allow_mixed_modes": not args.strict_mode,
            "allow_mixed_routes": not args.strict_route,
            "allow_mixed_providers": not args.strict_provider,
            "reject_anomalies": args.reject_anomalies,
            "redact_secrets": True,
            "include_raw_text": args.include_command,
        }
        if args.output_format == "json":
            print(json.dumps(rec.replay_report(**kwargs), indent=2, ensure_ascii=False))
        else:
            print(rec.format_latency_report(**kwargs))
    except (FileNotFoundError, ValueError, ComparabilityError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2
    return 0


def _cmd_compare(args: argparse.Namespace) -> int:
    try:
        base_rec = TelemetryRecorder.load_path(args.baseline, strict=True)
        cand_rec = TelemetryRecorder.load_path(args.candidate, strict=True)
        base_report = base_rec.replay_report(strict_clocks=True, redact_secrets=True)
        cand_report = cand_rec.replay_report(strict_clocks=True, redact_secrets=True)
        diff = compare_reports(base_report, cand_report, require_same_mode=args.require_same_mode)
        if args.output_format == "json":
            print(json.dumps(diff, indent=2, ensure_ascii=False))
        else:
            print(_format_compare_text(diff))
    except (FileNotFoundError, ValueError, ComparabilityError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2
    return 0


async def _run_offline_bench(rounds: int, output_jsonl: Path | None) -> TelemetryRecorder:
    from canopy_brain.protocol import ExecutionMode
    from canopy_brain.server import BrainSession

    sys.path.insert(0, str(ROOT / "brain" / "tests"))
    from planner_fixture import DirectoryAdapter, DirectorySpec

    spec = DirectorySpec("ollama", "directory")
    session = BrainSession(providers=[spec], mode=ExecutionMode.DRY_RUN, local_only=True)
    session.router.adapters[0] = DirectoryAdapter(spec)
    if output_jsonl is not None:
        if output_jsonl.exists():
            output_jsonl.unlink()
        session.telemetry.jsonl_path = output_jsonl
    for _ in range(max(1, rounds)):
        for prompt in DEFAULT_BENCH_PROMPTS:
            await session.run_task(prompt)
    return session.telemetry


def _cmd_bench(args: argparse.Namespace) -> int:
    if args.rounds < 1:
        print("Error: --rounds must be >= 1", file=sys.stderr)
        return 2
    try:
        rec = asyncio.run(_run_offline_bench(args.rounds, args.output))
        if args.output_format == "json":
            print(json.dumps(rec.replay_report(strict_clocks=True, redact_secrets=True), indent=2, ensure_ascii=False))
        else:
            print(rec.format_latency_report(strict_clocks=True, redact_secrets=True))
    except (ValueError, ComparabilityError) as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="latency-replay.py",
        description="Offline latency replay, comparison, and reproducible dry-run benchmark for Canopy JSONL telemetry.",
    )
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_replay = sub.add_parser("replay", help="Replay a JSONL file or directory of *.jsonl files")
    p_replay.add_argument("path", type=Path, help="Path to a .jsonl file or directory containing .jsonl files")
    p_replay.add_argument("--format", dest="output_format", choices=("text", "json"), default="text")
    p_replay.add_argument("--strict-mode", action="store_true", help="Reject samples with mixed execution modes")
    p_replay.add_argument("--strict-route", action="store_true", help="Reject samples with mixed routes")
    p_replay.add_argument("--strict-provider", action="store_true", help="Reject samples with mixed providers")
    p_replay.add_argument("--reject-anomalies", action="store_true", help="Reject runs containing timing anomalies")
    p_replay.add_argument(
        "--allow-missing-clock",
        action="store_true",
        help="Allow legacy samples without clock_origin (still rejects conflicting clock origins)",
    )
    p_replay.add_argument(
        "--include-command",
        action="store_true",
        help="Include redacted command/error text in output (omitted by default)",
    )

    p_cmp = sub.add_parser("compare", help="Compare two JSONL files or directories on the same clock origin")
    p_cmp.add_argument("baseline", type=Path, help="Baseline .jsonl file or directory")
    p_cmp.add_argument("candidate", type=Path, help="Candidate .jsonl file or directory")
    p_cmp.add_argument("--format", dest="output_format", choices=("text", "json"), default="text")
    p_cmp.add_argument("--require-same-mode", action="store_true", help="Reject comparisons across different modes")

    p_bench = sub.add_parser("bench", help="Run reproducible offline dry-run benchmark using fake:directory")
    p_bench.add_argument("--rounds", type=int, default=2, help="Number of prompt rounds (default: 2)")
    p_bench.add_argument("--format", dest="output_format", choices=("text", "json"), default="text")
    p_bench.add_argument("--output", type=Path, default=None, help="Optional path to write raw JSONL samples")

    return parser


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    if args.cmd == "replay":
        return _cmd_replay(args)
    if args.cmd == "compare":
        return _cmd_compare(args)
    if args.cmd == "bench":
        return _cmd_bench(args)
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
