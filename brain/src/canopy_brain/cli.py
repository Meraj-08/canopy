"""CLI entrypoint for `canopy-brain` (doctor, demo, run, serve, mcp, replay, bench)."""

from __future__ import annotations

import argparse
import asyncio
import json
import os
import platform
import sys
from pathlib import Path

from . import __version__
from .mcp_server import CanopyMCPServer
from .protocol import ExecutionMode
from .providers import DEFAULT_KEY_ENVS, parse_provider_spec
from .server import BrainSession, CanopyBrainServer
from .telemetry import TelemetryRecorder


def _cmd_doctor() -> int:
    print(f"Canopy Brain v{__version__} · Python {platform.python_version()} · {platform.system()} {platform.machine()}")
    print("\nAPI Keys detected (names only, never values):")
    for vendor, env_name in DEFAULT_KEY_ENVS.items():
        present = "SET" if os.environ.get(env_name) else "not set"
        print(f"  - {vendor:<12} ({env_name}): {present}")
    print("\nLocal servers supported without API keys: ollama:<model>, lmstudio:<model>, vllm:<model>, fake:demo")
    return 0


async def _cmd_demo() -> int:
    session = BrainSession(providers=[parse_provider_spec("fake:demo")], mode=ExecutionMode.DRY_RUN)
    print("=== Canopy v2.0 Offline Demo (Zero API Key, Dry-Run) ===")
    res_hi = await session.run_task("कैलकुलेटर खोलो")
    print(f"\n[1] 0ms Hindi Instant Path: {res_hi['task']['summary']} (route={res_hi['route']})")
    res_plan = await session.run_task("Highlight the search bar and guide me")
    print(f"[2] Streaming Planner + Overlay: {res_plan['task']['summary']} (route={res_plan['route']})")
    print("\n" + session.telemetry.format_table())
    return 0


async def _cmd_run(args: argparse.Namespace) -> int:
    specs = [parse_provider_spec(p) for p in args.provider.split(",")]
    mode = ExecutionMode(args.mode)
    session = BrainSession(
        providers=specs,
        mode=mode,
        drive_consent=(mode == ExecutionMode.DRIVE),
        max_cost_usd=args.max_cost,
    )
    out = await session.run_task(args.text)
    print(json.dumps(out, indent=2, ensure_ascii=False))
    return 0


async def _cmd_bench(args: argparse.Namespace) -> int:
    session = BrainSession(providers=[parse_provider_spec("fake:directory")], mode=ExecutionMode.DRY_RUN)
    prompts = [
        "Open Calculator",
        "कैलकुलेटर खोलो",
        "Open TextEdit left and Safari right",
        "Move it to the left",
        "Find Jev in Directory",
    ]
    for _ in range(args.rounds):
        for p in prompts:
            await session.run_task(p)
    print(session.telemetry.format_table())
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="canopy-brain", description="Canopy v2.0 Brain Engine CLI")
    sub = parser.add_subparsers(dest="cmd", required=True)

    sub.add_parser("doctor", help="Check environment, Python version, and available provider keys")
    sub.add_parser("demo", help="Run offline zero-key multilingual + overlay dry-run demo")

    p_run = sub.add_parser("run", help="Run a single request through Canopy Brain")
    p_run.add_argument("--text", required=True, help="Request in English, Hindi, or Hinglish")
    p_run.add_argument("--provider", default="fake:demo", help="Comma-separated fallback chain, e.g. gemini:gemini-2.5-flash,ollama:qwen2.5")
    p_run.add_argument("--mode", default="dry-run", choices=["dry-run", "guide", "background", "drive"])
    p_run.add_argument("--max-cost", type=float, default=2.0, help="Hard USD spend cap for this run")

    p_serve = sub.add_parser("serve", help="Start the local WebSocket brain server")
    p_serve.add_argument("--host", default="127.0.0.1")
    p_serve.add_argument("--port", type=int, default=8765)
    p_serve.add_argument("--provider", default="fake:demo")
    p_serve.add_argument("--max-cost", type=float, default=2.0, help="Hard USD spend cap for this server")
    p_serve.add_argument("--local-only", action="store_true", help="Block all remote outbound destinations")

    sub.add_parser("mcp", help="Start Canopy JSON-RPC 2.0 MCP server on stdio")

    p_replay = sub.add_parser("replay", help="Print 7-clock timing table from a JSONL telemetry file")
    p_replay.add_argument("path", type=Path)

    p_bench = sub.add_parser("bench", help="Run reproducible 7-clock local benchmark")
    p_bench.add_argument("--rounds", type=int, default=2)

    args = parser.parse_args(argv)
    if args.cmd == "doctor":
        return _cmd_doctor()
    if args.cmd == "demo":
        return asyncio.run(_cmd_demo())
    if args.cmd == "run":
        return asyncio.run(_cmd_run(args))
    if args.cmd == "serve":
        specs = [parse_provider_spec(p) for p in args.provider.split(",")]
        server = CanopyBrainServer(
            host=args.host,
            port=args.port,
            providers=specs,
            owner_token=os.getenv("CANOPY_OWNER_TOKEN"),
            max_cost_usd=args.max_cost,
            local_only=args.local_only,
        )
        print(f"Canopy Brain listening on ws://{args.host}:{args.port}/v1/session", file=sys.stderr)
        asyncio.run(server.serve_forever())
        return 0
    if args.cmd == "mcp":
        asyncio.run(CanopyMCPServer().serve_stdio())
        return 0
    if args.cmd == "replay":
        rec = TelemetryRecorder.load_jsonl(args.path)
        print(rec.format_table())
        return 0
    if args.cmd == "bench":
        return asyncio.run(_cmd_bench(args))
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
