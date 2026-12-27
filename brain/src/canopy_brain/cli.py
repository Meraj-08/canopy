"""CLI entrypoint for `canopy-brain` (doctor, run, serve, mcp, replay, qualify)."""

from __future__ import annotations

import argparse
import asyncio
import importlib.metadata
import importlib.util
import json
import os
import platform
import shutil
import stat
import subprocess
import sys
from collections.abc import Callable, Mapping
from pathlib import Path
from typing import Any

from . import __version__
from .app_lifeline import serve_until_stopped, take_lifeline
from .decider import DecisionConfig
from .external_claude import (
    AUTH_METHODS as CLAUDE_EXTERNAL_AUTH_METHODS,
    ExternalClaudeError,
    HandoffPackage,
    inspect_status as inspect_external_claude_status,
    login_official as login_external_claude,
    run_stream_bridge as run_external_claude_bridge,
)
from .mcp_connect import AGENTS_BY_ID as MCP_CONNECT_AGENTS, run_connect_cli
from .mcp_server import CanopyMCPServer
from .protocol import ExecutionMode
from .providers import BudgetGuard, DEFAULT_KEY_ENVS, ProviderSpec, parse_provider_spec
from .egress.policy import EgressViolation
from .subscription import bridge
from .realtime.live_contract import LIVE_PROVIDER
from .qualification import (
    evaluate_qualification_payload,
    format_measurement_markdown,
    format_measurement_text,
    format_qualification_markdown,
    format_qualification_text,
    sample_qualification_schema,
)
from .server import BrainSession, CanopyBrainServer
from .telemetry import TelemetryRecorder

LOOPBACK_HOSTS = frozenset({"127.0.0.1", "localhost", "::1"})
REQUIRED_DEPENDENCIES = ("httpx", "websockets")
OPTIONAL_DEPENDENCIES = ("pytest",)
MIN_PYTHON_VERSION = (3, 11)
MIN_OWNER_TOKEN_LENGTH = 32


def _default_module_probe(name: str) -> str | None:
    """Return installed distribution version if importable, without importing it."""
    if importlib.util.find_spec(name) is None:
        return None
    try:
        return importlib.metadata.version(name)
    except importlib.metadata.PackageNotFoundError:
        return "installed (version unknown)"


def _default_signing_probe(bundle_path: Path) -> dict[str, Any]:
    """Read-only codesign inspection. Never touches keychains or the network."""
    if platform.system() != "Darwin" or shutil.which("codesign") is None:
        return {"available": False, "class": "unknown", "identity": None, "team_id": None}
    try:
        verify = subprocess.run(
            ["codesign", "--verify", "--strict", str(bundle_path)],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
        detail = subprocess.run(
            ["codesign", "-dv", "--verbose=4", str(bundle_path)],
            capture_output=True,
            text=True,
            timeout=5,
            check=False,
        )
    except (OSError, subprocess.SubprocessError) as exc:
        return {"available": False, "class": "unknown", "identity": None, "team_id": None, "error": str(exc)}

    combined = f"{detail.stdout}\n{detail.stderr}"
    signature = ""
    authority = ""
    team_id = ""
    for line in combined.splitlines():
        if line.startswith("Signature=") and not signature:
            signature = line.split("=", 1)[1].strip()
        elif line.startswith("Authority=") and not authority:
            authority = line.split("=", 1)[1].strip()
        elif line.startswith("TeamIdentifier=") and not team_id:
            team_id = line.split("=", 1)[1].strip()

    if verify.returncode != 0:
        return {
            "available": True,
            "verified": False,
            "class": "unsigned-or-invalid",
            "identity": None,
            "team_id": None,
        }
    if signature == "adhoc":
        return {
            "available": True,
            "verified": True,
            "class": "ad-hoc",
            "identity": "ad-hoc (-)",
            "team_id": None,
        }
    if authority.startswith("Developer ID Application:"):
        return {
            "available": True,
            "verified": True,
            "class": "developer-id",
            "identity": authority,
            "team_id": None if team_id in ("", "not set") else team_id,
        }
    return {
        "available": True,
        "verified": True,
        "class": "custom" if authority else "unknown",
        "identity": authority or None,
        "team_id": None if team_id in ("", "not set") else team_id,
    }


def missing_bundle_parts(bundle_path: Path) -> list[str]:
    required = (
        "Contents/Info.plist",
        "Contents/MacOS/Canopy",
        "Contents/Resources/Canopy.icns",
        "Contents/Resources/hindi.gbnf",
    )
    missing = [rel for rel in required if not (bundle_path / rel).exists()]
    notices = "Contents/Resources/ThirdPartyNotices.txt"
    try:
        info = (bundle_path / notices).lstat()
        if not stat.S_ISREG(info.st_mode) or not info.st_size:
            missing.append(notices)
    except OSError:
        missing.append(notices)
    return missing


def _check_bundle_layout(bundle_path: Path) -> tuple[bool, list[str]]:
    issues = [f"missing {rel}" for rel in missing_bundle_parts(bundle_path)]
    w_bin = bundle_path / "Contents" / "MacOS" / "whisper-cli"
    w_model = bundle_path / "Contents" / "Resources" / "ggml-base.bin"
    bin_present = os.path.lexists(w_bin)
    model_present = os.path.lexists(w_model)

    if model_present and not bin_present:
        issues.append("incomplete whisper bundle (ggml-base.bin present without whisper-cli)")
    if bin_present:
        try:
            bin_stat = w_bin.lstat()
        except OSError:
            issues.append("cannot inspect whisper-cli helper")
        else:
            if not stat.S_ISREG(bin_stat.st_mode):
                issues.append("unsafe whisper-cli helper (expected regular non-symlink file)")
            elif not os.access(w_bin, os.X_OK):
                issues.append("whisper-cli helper is not executable")
    if model_present:
        try:
            model_stat = w_model.lstat()
        except OSError:
            issues.append("cannot inspect ggml-base.bin model")
        else:
            if not stat.S_ISREG(model_stat.st_mode):
                issues.append("unsafe ggml-base.bin model (expected regular non-symlink file)")
            elif model_stat.st_size <= 0 or not os.access(w_model, os.R_OK):
                issues.append("ggml-base.bin model is empty or unreadable")
    return (len(issues) == 0, issues)


def _discover_default_bundle() -> Path | None:
    # brain/src/canopy_brain/cli.py -> repo root is 3 parents up
    candidate = Path(__file__).resolve().parents[3] / "dist" / "Canopy.app"
    return candidate if candidate.exists() else None


def collect_doctor_report(
    *,
    host: str = "127.0.0.1",
    port: int = 8765,
    app_bundle: Path | None = None,
    environ: Mapping[str, str] | None = None,
    python_version: tuple[int, int, int] | None = None,
    python_executable: str | None = None,
    in_virtualenv: bool | None = None,
    module_probe: Callable[[str], str | None] | None = None,
    signing_probe: Callable[[Path], dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Collect clean-Mac runtime readiness diagnostics without network calls or reading secrets."""
    env = os.environ if environ is None else environ
    py_ver = tuple(sys.version_info[:3]) if python_version is None else python_version
    py_ver_str = f"{py_ver[0]}.{py_ver[1]}.{py_ver[2]}"
    py_exec = sys.executable if python_executable is None else python_executable
    is_venv = (sys.prefix != sys.base_prefix) if in_virtualenv is None else in_virtualenv
    probe_mod = _default_module_probe if module_probe is None else module_probe
    probe_sig = _default_signing_probe if signing_probe is None else signing_probe

    checks: list[dict[str, Any]] = []

    def add_check(check_id: str, status: str, message: str, remediation: str | None = None) -> None:
        item: dict[str, Any] = {"id": check_id, "status": status, "message": message}
        if remediation:
            item["remediation"] = remediation
        checks.append(item)

    # 1. Python version check
    if py_ver >= MIN_PYTHON_VERSION:
        add_check(
            "python_version",
            "ready",
            f"Python {py_ver_str} meets minimum requirement (>= {MIN_PYTHON_VERSION[0]}.{MIN_PYTHON_VERSION[1]}).",
        )
    else:
        add_check(
            "python_version",
            "blocked",
            f"Python {py_ver_str} is below required {MIN_PYTHON_VERSION[0]}.{MIN_PYTHON_VERSION[1]}+.",
            "Install Python 3.11+ and recreate .venv with it.",
        )

    if is_venv:
        add_check("python_isolation", "ready", f"Running inside isolated virtual environment ({py_exec}).")
    else:
        add_check(
            "python_isolation",
            "warning",
            f"Running outside a virtual environment ({py_exec}); clean-Mac dependency isolation is not guaranteed.",
            "Create and use .venv with Python 3.11+.",
        )

    # 2. Required and optional dependencies (offline metadata/find_spec only)
    deps_status: dict[str, dict[str, Any]] = {}
    missing_required: list[str] = []
    for pkg in REQUIRED_DEPENDENCIES:
        ver = probe_mod(pkg)
        present = ver is not None
        deps_status[pkg] = {"required": True, "present": present, "version": ver}
        if not present:
            missing_required.append(pkg)
    for pkg in OPTIONAL_DEPENDENCIES:
        ver = probe_mod(pkg)
        deps_status[pkg] = {"required": False, "present": ver is not None, "version": ver}

    if not missing_required:
        installed_summary = ", ".join(f"{p}={deps_status[p]['version']}" for p in REQUIRED_DEPENDENCIES)
        add_check("dependencies", "ready", f"All required Python dependencies available ({installed_summary}).")
    else:
        add_check(
            "dependencies",
            "blocked",
            f"Missing required Python dependencies: {', '.join(missing_required)}.",
            f"Install offline or in .venv: .venv/bin/python -m pip install {' '.join(missing_required)}",
        )

    # 3. Loopback bind policy (no sockets opened, no network access)
    port_ok = isinstance(port, int) and not isinstance(port, bool) and 1024 <= port <= 65535
    host_ok = host in LOOPBACK_HOSTS
    if host_ok and port_ok:
        add_check("loopback_bind", "ready", f"Bind target {host}:{port} enforces loopback-only unprivileged access.")
    elif not host_ok:
        add_check(
            "loopback_bind",
            "blocked",
            f"Refusing non-loopback bind host '{host}'.",
            "Use 127.0.0.1, localhost, or ::1.",
        )
    else:
        add_check(
            "loopback_bind",
            "blocked",
            f"Port {port} is outside the valid unprivileged range (1024-65535).",
            "Choose a port between 1024 and 65535 (default: 8765).",
        )

    # 4. Per-launch owner token presence (never reads/prints token value)
    raw_token = env.get("CANOPY_OWNER_TOKEN")
    if raw_token and raw_token == raw_token.strip() and len(raw_token) >= MIN_OWNER_TOKEN_LENGTH:
        add_check("owner_token", "ready", "CANOPY_OWNER_TOKEN is set (value redacted).")
    elif raw_token:
        add_check(
            "owner_token",
            "warning",
            f"CANOPY_OWNER_TOKEN is set but shorter than {MIN_OWNER_TOKEN_LENGTH} chars or has whitespace (value redacted).",
            "Let Canopy.app inject a fresh per-launch token when launching the server.",
        )
    else:
        add_check(
            "owner_token",
            "warning",
            "CANOPY_OWNER_TOKEN is not set (expected outside an app-launched child session).",
            "Canopy.app generates and injects a fresh per-launch owner token automatically.",
        )

    # 5. Packaging & signing identity caveats (read-only, no keychain writes)
    bundle = app_bundle if app_bundle is not None else _discover_default_bundle()
    signing_summary: dict[str, Any] = {"bundle_path": str(bundle) if bundle else None, "class": "not-bundled"}
    if bundle is None or not bundle.exists():
        add_check(
            "packaging_signing",
            "warning",
            "No Canopy.app bundle found; clean-Mac packaging and stable signing identity are unverified.",
            "Run ./scripts/bundle.sh and ./scripts/bundle.sh --verify-only; use a Developer ID Application identity for TCC upgrade persistence.",
        )
    else:
        layout_ok, layout_issues = _check_bundle_layout(bundle)
        if layout_ok:
            add_check("bundle_layout", "ready", f"Canopy.app bundle layout looks complete at {bundle}.")
        else:
            add_check(
                "bundle_layout",
                "blocked",
                f"Canopy.app layout issues at {bundle}: {'; '.join(layout_issues)}.",
                "Rebuild with ./scripts/bundle.sh and verify with ./scripts/bundle.sh --verify-only.",
            )

        sig = probe_sig(bundle)
        sig_class = sig.get("class", "unknown")
        signing_summary = {
            "bundle_path": str(bundle),
            "class": sig_class,
            "identity": sig.get("identity"),
            "team_id": sig.get("team_id"),
            "verified": sig.get("verified"),
        }
        if sig_class == "developer-id":
            add_check(
                "packaging_signing",
                "ready",
                f"Bundle is signed with Developer ID ({sig.get('identity')}); stable code identity supports TCC persistence across upgrades (notarization still required for Gatekeeper).",
            )
        elif sig_class == "ad-hoc":
            add_check(
                "packaging_signing",
                "warning",
                "Bundle uses ad-hoc signing; rebuilds change CDHash and risk breaking macOS TCC permission persistence (Accessibility, Screen Recording, Microphone, Camera).",
                "Sign with 'Developer ID Application: <Team>' via CANOPY_SIGN_IDENTITY, or remove and re-add the app in System Settings after rebuild.",
            )
        elif sig_class == "unsigned-or-invalid":
            add_check(
                "packaging_signing",
                "blocked",
                f"Bundle signature verification failed for {bundle}.",
                "Re-sign via ./scripts/bundle.sh and confirm with ./scripts/bundle.sh --verify-only.",
            )
        else:
            add_check(
                "packaging_signing",
                "warning",
                f"Could not confirm a Developer ID signature for {bundle} (class={sig_class}).",
                "Inspect locally with 'codesign -dv --verbose=4 <bundle>' or './scripts/bundle.sh --verify-only'.",
            )

    # Accessibility TCC caveat (applies on macOS regardless of bundle state)
    add_check(
        "accessibility_tcc_caveat",
        "warning",
        "Accessibility (AX) has no Info.plist usage description key on macOS; runtime AXIsProcessTrusted() requires manual System Settings approval.",
    )

    # 6. Provider env var presence only (never reads/prints values)
    key_presence = {vendor: bool(env.get(env_name)) for vendor, env_name in DEFAULT_KEY_ENVS.items()}

    statuses = {c["status"] for c in checks}
    if "blocked" in statuses:
        overall = "blocked"
    elif "warning" in statuses:
        overall = "warning"
    else:
        overall = "ready"

    return {
        "version": __version__,
        "status": overall,
        "platform": {"system": platform.system(), "machine": platform.machine()},
        "python": {"version": py_ver_str, "executable": py_exec, "in_virtualenv": is_venv},
        "dependencies": deps_status,
        "loopback": {"host": host, "port": port, "valid": host_ok and port_ok},
        "signing": signing_summary,
        "provider_keys_present": key_presence,
        "local_servers_supported": ["ollama:<model>", "lmstudio:<model>", "vllm:<model>"],
        "network_calls_made": False,
        "credentials_accessed": False,
        "checks": checks,
    }


def _format_doctor_report(report: dict[str, Any]) -> str:
    py = report["python"]
    plat = report["platform"]
    lines = [
        f"Canopy Brain v{report['version']} · Python {py['version']} · {plat['system']} {plat['machine']}",
        f"Overall readiness: {report['status'].upper()} (offline check; no network calls or credential reads)",
        "",
        "Runtime readiness checks:",
    ]
    for check in report["checks"]:
        lines.append(f"  [{check['status'].upper()}] {check['id']}: {check['message']}")
        if check.get("remediation"):
            lines.append(f"          fix: {check['remediation']}")

    lines.append("\nDependencies:")
    for pkg, info in report["dependencies"].items():
        kind = "required" if info["required"] else "optional"
        state = info["version"] if info["present"] else "MISSING"
        lines.append(f"  - {pkg:<12} ({kind}): {state}")

    lines.append("\nAPI Keys detected (names only, never values):")
    for vendor, env_name in DEFAULT_KEY_ENVS.items():
        present = "SET" if report["provider_keys_present"].get(vendor) else "not set"
        lines.append(f"  - {vendor:<12} ({env_name}): {present}")
    lines.append("\nLocal servers supported without API keys: ollama:<model>, lmstudio:<model>, vllm:<model>")
    return "\n".join(lines)


def _cmd_doctor(
    *,
    json_output: bool = False,
    host: str = "127.0.0.1",
    port: int = 8765,
    app_bundle: Path | None = None,
) -> int:
    report = collect_doctor_report(host=host, port=port, app_bundle=app_bundle)
    if json_output:
        print(json.dumps(report, indent=2))
    else:
        print(_format_doctor_report(report))
    return 1 if report["status"] == "blocked" else 0


def _legacy_placeholder(chain: str | None) -> bool:
    return bool(chain and chain.strip().lower() == "fake:demo")


def _providers(chain: str | None) -> list[ProviderSpec]:
    if not chain or not chain.strip() or _legacy_placeholder(chain):
        return []
    return [parse_provider_spec(spec) for spec in chain.split(",")]


def _decision_config(args: argparse.Namespace) -> DecisionConfig:
    config = DecisionConfig(backend=args.decider, allow_text=args.decider_allow_text,
                            allow_paid=args.decider_allow_paid, timeout_s=args.decider_timeout,
                            allow_plan_age=getattr(args, "decider_allow_plan_age", False))
    if args.local_only and config.allow_paid:
        raise ValueError("--local-only blocks OpenAI Decisions")
    return config


async def _cmd_run(args: argparse.Namespace) -> int:
    specs = _providers(args.provider)
    mode = ExecutionMode(args.mode)
    session = BrainSession(
        providers=specs,
        decider_backend=_decision_config(args),
        mode=mode,
        drive_consent=(mode == ExecutionMode.DRIVE),
        max_cost_usd=args.max_cost,
        local_only=args.local_only,
        subscription_allow_cloud=args.subscription_allow_cloud,
        subscription_allow_fallback=args.subscription_allow_fallback,
        subscription_provider_billing=args.subscription_provider_billing,
    )
    try:
        out = await session.run_task(args.text)
    except EgressViolation as exc:
        print(str(exc), file=sys.stderr)
        return 1
    print(json.dumps(out, indent=2, ensure_ascii=False))
    return int("provider_error" in out)


def _cmd_qualify(
    *,
    input_path: Path | None,
    output_format: str = "text",
    sample_schema: bool = False,
    measurement_only: bool = False,
) -> int:
    if sample_schema:
        print(json.dumps(sample_qualification_schema(), indent=2, ensure_ascii=False))
        return 0
    if input_path is None:
        print("Error: --input <trials.json> is required unless --sample-schema is set.", file=sys.stderr)
        return 2
    try:
        raw_text = input_path.read_text(encoding="utf-8")
        payload = json.loads(raw_text)
        report = evaluate_qualification_payload(payload)
    except (OSError, json.JSONDecodeError, ValueError) as exc:
        print(f"Error loading qualification input '{input_path}': {exc}", file=sys.stderr)
        return 2

    if measurement_only:
        measurement = report.measurement
        if output_format == "json":
            payload = measurement.to_dict() if measurement is not None else None
            print(json.dumps(payload, indent=2, ensure_ascii=False))
        elif output_format == "markdown":
            print(format_measurement_markdown(measurement))
        else:
            print(format_measurement_text(measurement))
        return 0

    if output_format == "json":
        print(json.dumps(report.to_dict(), indent=2, ensure_ascii=False))
    elif output_format == "markdown":
        print(format_qualification_markdown(report))
    else:
        print(format_qualification_text(report))
    return 0 if report.overall_status == "pass" else 1


def _max_cost(value: str) -> float:
    try:
        return BudgetGuard.validate_max_usd(float(value))
    except ValueError as exc:
        raise argparse.ArgumentTypeError("Cost must be finite and nonnegative") from exc


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="canopy-brain", description="Canopy v2.0 Brain Engine CLI")
    sub = parser.add_subparsers(dest="cmd", required=True)

    p_doctor = sub.add_parser("doctor", help="Check environment, Python version, dependencies, loopback bind, and packaging caveats")
    p_doctor.add_argument("--json", action="store_true", help="Emit structured JSON readiness report")
    p_doctor.add_argument("--host", default="127.0.0.1", help="Loopback bind host to validate (default: 127.0.0.1)")
    p_doctor.add_argument("--port", type=int, default=8765, help="Unprivileged port to validate (default: 8765)")
    p_doctor.add_argument("--app-bundle", type=Path, default=None, help="Optional path to Canopy.app for read-only packaging/signing checks")

    p_run = sub.add_parser("run", help="Run a single request through Canopy Brain")
    p_run.add_argument("--text", required=True, help="Request in English, Hindi, or Hinglish")
    p_run.add_argument("--provider", help="Comma-separated fallback chain. Cloud attempts may incur charges.")
    p_run.add_argument("--mode", default="dry-run", choices=["dry-run", "guide", "background", "drive"])
    p_run.add_argument("--max-cost", type=_max_cost, default=2.0, help="Estimated USD budget for this run")

    p_serve = sub.add_parser("serve", help="Start the local WebSocket brain server")
    p_serve.add_argument("--host", default="127.0.0.1")
    p_serve.add_argument("--port", type=int, default=8765)
    p_serve.add_argument("--checkpoint-db", type=Path,
                         help="Owner-only SQLite file for encrypted Drive pauses (requires checkpoints extra)")
    p_serve.add_argument("--provider")
    p_serve.add_argument("--max-cost", type=_max_cost, default=2.0, help="Estimated USD budget for this server")
    p_serve.add_argument("--local-only", action="store_true", help="Block all remote outbound destinations")
    p_serve.add_argument("--live", choices=[LIVE_PROVIDER], default=None,
                         help="Let an opted-in app session keep one hosted live view of the shared window. May cost money.")

    p_run.add_argument("--local-only", action="store_true", help="Block all remote outbound destinations")
    p_serve.add_argument("--decider-allow-plan-age", action="store_true",
                         help="Allow an additional yes/no staleness check using elapsed planner milliseconds only")
    for planner_parser in (p_run, p_serve):
        planner_parser.add_argument("--decider", default="local", metavar="BACKEND",
                                    help="local (default), structured:vllm:MODEL or openai:gpt-6-luna")
        planner_parser.add_argument("--decider-allow-text", action="store_true",
                                    help="Send bounded command verbs and control labels for action risk checks "
                                         "to the selected decision model")
        planner_parser.add_argument("--decider-allow-paid", action="store_true",
                                    help="Authorize paid OpenAI Decisions requests using OPENAI_API_KEY")
        planner_parser.add_argument("--decider-timeout", type=float, default=2.0, metavar="SECONDS",
                                    help="Per-decision deadline in seconds (default 2, maximum 30)")
        planner_parser.add_argument("--subscription-allow-cloud", action="store_true",
                                    help="Allow planner data to reach explicitly selected subscription providers")
        planner_parser.add_argument("--subscription-provider-billing", metavar="PRIMARY_ROUTE",
                                    help="Allow provider-managed billing for the selected primary only. "
                                         "Provider credits or automatic reload may cost money.")
        planner_parser.add_argument("--subscription-allow-fallback", action="store_true",
                                    help="Advance along the explicit subscription chain on quota exhaustion")

    p_subscription = sub.add_parser("subscription", help="Inspect, sign in to or sign out of a subscription provider")
    p_subscription.add_argument("action", choices=["status", "models", "login", "logout"])
    p_subscription.add_argument("--route", required=True, help="Subscription route ID")
    p_subscription.add_argument("--allow-cloud", action="store_true")

    p_ext = sub.add_parser(
        "external-agent",
        help="Local opt-in external Claude Code ACP agent (uses user's unmodified local CLI & claude-agent-acp)",
    )
    ext_sub = p_ext.add_subparsers(dest="ext_action", required=True)

    p_ext_status = ext_sub.add_parser("status", help="Inspect Claude CLI, claude-agent-acp, auth, and independent MCP availability")
    p_ext_status.add_argument("--enable-external-agent", action="store_true", help="Explicit local opt-in (disabled by default)")
    p_ext_status.add_argument("--attach-mcp", action="store_true", help="Evaluate MCP status assuming scoped Canopy MCP attachment")
    p_ext_status.add_argument("--skip-auth-check", action="store_true", help="Skip invoking `claude auth status`")
    p_ext_status.add_argument("--managed-settings", type=Path, default=None, help="Override Claude managed-settings.json path")

    p_ext_login = ext_sub.add_parser("login", help="Launch official unmodified `claude auth login` without capturing credentials")
    p_ext_login.add_argument("--enable-external-agent", action="store_true", help="Explicit local opt-in (disabled by default)")
    p_ext_login.add_argument(
        "--method",
        default="claudeai",
        choices=list(CLAUDE_EXTERNAL_AUTH_METHODS),
        help="Official native Claude CLI auth method (default: claudeai)",
    )

    p_ext_run = ext_sub.add_parser("run", help="Run a local `claude-agent-acp` NDJSON bridge session")
    p_ext_run.add_argument("--enable-external-agent", action="store_true", help="Explicit local opt-in (disabled by default)")
    p_ext_run.add_argument("--cwd", type=Path, default=Path.cwd(), help="Workspace directory for Claude Code")
    p_ext_run.add_argument("--attach-mcp", action="store_true", help="Attach scoped paired Canopy MCP server (requires CANOPY_MCP_TOKEN)")
    p_ext_run.add_argument("--require-mcp", action="store_true", help="Fail closed if Canopy MCP is blocked or unavailable")
    p_ext_run.add_argument("--prompt", default=None, help="Optional initial prompt text")
    p_ext_run.add_argument("--handoff-json", type=Path, default=None, help="Optional JSON file describing a safe Canopy handoff")
    p_ext_run.add_argument("--managed-settings", type=Path, default=None, help="Override Claude managed-settings.json path")

    p_mcp = sub.add_parser("mcp", help="Start Canopy JSON-RPC 2.0 MCP server on stdio")
    p_mcp.add_argument("--status", action="store_true", help="Check the native Canopy pairing without starting MCP")

    for verb, help_text in (
        ("connect", "Register Canopy's stdio MCP server with local coding agents"),
        ("disconnect", "Remove Canopy's stdio MCP server entry from local coding agents"),
    ):
        p_conn = sub.add_parser(verb, help=help_text)
        p_conn.add_argument(
            "--agent",
            dest="agents",
            action="append",
            choices=[*MCP_CONNECT_AGENTS.keys(), "all"],
            help="Target agent (repeat for multiple; defaults to all)",
        )
        p_conn.add_argument("--home", type=Path, default=None, help="Override home directory containing agent configs")
        p_conn.add_argument("--dry-run", action="store_true", help="Show the exact config changes without writing")
        p_conn.add_argument("--yes", action="store_true", help="Apply changes after printing the exact diff")
        if verb == "connect":
            p_conn.add_argument("--python", dest="python_exec", default=None, help="Python executable for the stdio launcher")
            p_conn.add_argument("--launcher", type=Path, default=None, help="Path to scripts/claude-mcp.py")

    p_replay = sub.add_parser("replay", help="Print 7-clock timing table from a JSONL telemetry file")
    p_replay.add_argument("path", type=Path)

    p_qualify = sub.add_parser(
        "qualify",
        help="Evaluate Section 6 paired trials, interaction budgets, and voice cohorts",
    )
    p_qualify.add_argument("--input", type=Path, default=None, help="Path to qualification trials JSON file")
    p_qualify.add_argument(
        "--format",
        dest="output_format",
        default="text",
        choices=["text", "json", "markdown"],
        help="Scorecard output format (default: text)",
    )
    p_qualify.add_argument(
        "--sample-schema",
        action="store_true",
        help="Print the example Section 6 qualification JSON schema and exit",
    )
    p_qualify.add_argument(
        "--measurement-only",
        action="store_true",
        help="Print P2 fixture and human-app tables and exit 0 when the input loads. "
        "Does not change the default qualify exit code. Does not publish a cross-product score.",
    )

    args = parser.parse_args(argv)
    if args.cmd == "doctor":
        return _cmd_doctor(
            json_output=args.json,
            host=args.host,
            port=args.port,
            app_bundle=args.app_bundle,
        )
    if args.cmd == "subscription":
        report, status = asyncio.run(bridge(args.action, args.route, allow_cloud=args.allow_cloud))
        print(json.dumps(report))
        return status
    if args.cmd == "external-agent":
        if args.ext_action == "status":
            report = asyncio.run(
                inspect_external_claude_status(
                    opt_in=args.enable_external_agent,
                    mcp_token=os.getenv("CANOPY_MCP_TOKEN", ""),
                    managed_settings_path=args.managed_settings,
                    attach_mcp_requested=args.attach_mcp,
                    check_auth=not args.skip_auth_check,
                )
            )
            print(json.dumps(report))
            return 0 if report["code"] == "ready" else 1
        if args.ext_action == "login":
            try:
                report = asyncio.run(
                    login_external_claude(
                        opt_in=args.enable_external_agent,
                        method=args.method,
                    )
                )
                print(json.dumps(report))
                return 0
            except ExternalClaudeError as exc:
                print(json.dumps({
                    "schema_version": 1,
                    "agent": "claude-code",
                    "code": exc.code,
                    "detail": exc.detail,
                }))
                return 1
        if args.ext_action == "run":
            handoff_pkg = None
            if args.handoff_json is not None:
                try:
                    raw = json.loads(args.handoff_json.read_text(encoding="utf-8"))
                    handoff_pkg = HandoffPackage.from_dict(raw)
                except (OSError, UnicodeError, json.JSONDecodeError, ExternalClaudeError) as exc:
                    detail = exc.detail if isinstance(exc, ExternalClaudeError) else str(exc)
                    print(json.dumps({"type": "error", "code": "invalid_handoff", "detail": detail}))
                    return 1
            return asyncio.run(
                run_external_claude_bridge(
                    cwd=args.cwd,
                    opt_in=args.enable_external_agent,
                    attach_mcp=args.attach_mcp,
                    require_mcp=args.require_mcp,
                    mcp_token=os.getenv("CANOPY_MCP_TOKEN", "") or None,
                    handoff=handoff_pkg,
                    initial_prompt=args.prompt,
                    managed_settings_path=args.managed_settings,
                )
            )
    if args.cmd in {"run", "serve"} and args.subscription_provider_billing:
        print("Provider credits or automatic reload may cost money beyond Canopy’s spend cap.", file=sys.stderr)
    if args.cmd == "run":
        try:
            return asyncio.run(_cmd_run(args))
        except ValueError as exc:
            parser.error(str(exc))
    if args.cmd == "serve":
        lifeline = take_lifeline()
        try:
            specs = _providers(args.provider)
            decider = _decision_config(args)
            owner_token = os.getenv("CANOPY_OWNER_TOKEN")
            if decider.allow_text:
                if args.host not in LOOPBACK_HOSTS:
                    raise ValueError("Decision models require a loopback server")
                if (not owner_token or len(owner_token) < MIN_OWNER_TOKEN_LENGTH
                        or any(c.isspace() for c in owner_token)):
                    raise ValueError("Decision models require a per-launch CANOPY_OWNER_TOKEN")
            server = CanopyBrainServer(
                host=args.host,
                port=args.port,
                providers=specs,
                legacy_placeholder=_legacy_placeholder(args.provider),
                **({"decider_backend": decider} if decider.allow_text else {}),
                owner_token=owner_token,
                **({"checkpoint_db": args.checkpoint_db} if args.checkpoint_db else {}),
                **({"journal_db": Path.home() / "Library/Application Support/Canopy/journal.sqlite"}
                   if owner_token and not args.checkpoint_db else {}),
                max_cost_usd=args.max_cost,
                local_only=args.local_only,
                subscription_allow_cloud=args.subscription_allow_cloud,
                subscription_allow_fallback=args.subscription_allow_fallback,
                subscription_provider_billing=args.subscription_provider_billing,
                live_provider=args.live,
            )
        except ValueError as exc:
            parser.error(str(exc))
        if not specs:
            print("no_model: Pip can follow direct commands. Connect a model for everything else.", file=sys.stderr)
        print(f"Canopy Brain listening on ws://{args.host}:{args.port}/v1/session", file=sys.stderr)
        asyncio.run(serve_until_stopped(server.serve_forever(), lifeline))
        return 0
    if args.cmd == "mcp":
        server = CanopyMCPServer()
        if args.status:
            status = asyncio.run(server.availability())
            print(json.dumps(status))
            return int(status["native"] != "available")
        asyncio.run(server.serve_stdio())
        return 0
    if args.cmd in ("connect", "disconnect"):
        return run_connect_cli(
            action=args.cmd,
            selected_agents=args.agents,
            home=args.home,
            python_exec=getattr(args, "python_exec", None),
            launcher=getattr(args, "launcher", None),
            dry_run=args.dry_run,
            yes=args.yes,
        )
    if args.cmd == "replay":
        rec = TelemetryRecorder.load_jsonl(args.path)
        print(rec.format_table())
        return 0
    if args.cmd == "qualify":
        return _cmd_qualify(
            input_path=args.input,
            output_format=args.output_format,
            sample_schema=args.sample_schema,
            measurement_only=args.measurement_only,
        )
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
