#!/usr/bin/env python3
"""Read-only combined Canopy doctor (app-owned readiness.json + terminal & environment checks).

Zero network calls, zero Keychain/credential reads, zero permission prompts, and
zero execution of target app binaries.
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import shutil
import struct
import sys
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO_ROOT / "brain" / "src"))

OFFLINE_GUIDANCE = (
    "Without internet, direct Mac commands (such as opening apps, arranging windows, "
    "scrolling, and typing exact words) and local models on this Mac still work. "
    "Online models, manual update checks, and Whisper model downloads require internet "
    "and stop with a clear message when offline."
)
DEFAULT_MIN_DISK_MB = 1024
DEFAULT_WARN_DISK_MB = 8192
ONLINE_RECIPIENTS = frozenset({
    "openai", "google_gemini", "anthropic", "openrouter",
    "codex", "antigravity", "grok",
})


def _mach_o_archs(path: Path) -> list[str]:
    """Read Mach-O CPU architectures passively without executing the binary."""
    if not path.is_file() or path.is_symlink():
        return []
    try:
        raw = path.read_bytes()[:4096]
    except OSError:
        return []
    if len(raw) < 8:
        return []
    (magic_be,) = struct.unpack(">I", raw[:4])
    (magic_le,) = struct.unpack("<I", raw[:4])
    cputypes: list[int] = []
    if magic_be in (0xCAFEBABE, 0xCAFEBABF):
        (nfat,) = struct.unpack(">I", raw[4:8])
        stride = 20 if magic_be == 0xCAFEBABE else 32
        for i in range(min(nfat, 16)):
            off = 8 + i * stride
            if off + 4 <= len(raw):
                (ct,) = struct.unpack(">i", raw[off : off + 4])
                cputypes.append(ct)
    elif magic_le in (0xFEEDFACE, 0xFEEDFACF):
        (ct,) = struct.unpack("<i", raw[4:8])
        cputypes.append(ct)
    elif magic_be in (0xFEEDFACE, 0xFEEDFACF):
        (ct,) = struct.unpack(">i", raw[4:8])
        cputypes.append(ct)
    mapping = {0x0100000C: "arm64", 0x01000007: "x86_64"}
    return [mapping.get(c, hex(c)) for c in cputypes]


def _resolve_disk_probe_dir(readiness_path: Path | None) -> Path:
    candidate = readiness_path.parent if readiness_path is not None else Path.home()
    while not candidate.exists() and candidate != candidate.parent:
        candidate = candidate.parent
    return candidate


def _available_disk_mb(probe_dir: Path, simulated_free_mb: int | None) -> int | None:
    if simulated_free_mb is not None:
        return simulated_free_mb
    env_override = os.environ.get("CANOPY_AVAILABLE_DISK_MB")
    if env_override is not None and env_override.strip().isdigit():
        return int(env_override.strip())
    try:
        usage = shutil.disk_usage(probe_dir)
        return int(usage.free // (1024 * 1024))
    except OSError:
        return None


def _discover_bundle(explicit: Path | None) -> Path | None:
    if explicit is not None:
        return explicit
    for candidate in (REPO_ROOT / "dist" / "Canopy.app", Path("/Applications/Canopy.app")):
        if candidate.exists():
            return candidate
    return None


def _collect_environment_checks(
    *,
    app_bundle: Path | None,
    readiness_path: Path | None,
    app_readiness: dict[str, Any],
    host_arch: str,
    simulated_free_mb: int | None,
) -> tuple[list[dict[str, Any]], list[dict[str, str]]]:
    checks: list[dict[str, Any]] = []
    fixes: list[dict[str, str]] = []

    def add_check(cid: str, status: str, message: str, remediation: str | None = None) -> None:
        entry: dict[str, Any] = {"id": cid, "status": status, "message": message}
        if remediation:
            entry["remediation"] = remediation
        checks.append(entry)
        if status in ("blocked", "warning") and remediation:
            fixes.append({
                "scope": "environment",
                "category": cid,
                "id": cid,
                "message": message,
                "fix": remediation,
            })

    # 1. Low disk check
    probe_dir = _resolve_disk_probe_dir(readiness_path)
    free_mb = _available_disk_mb(probe_dir, simulated_free_mb)
    min_mb = int(os.environ.get("CANOPY_MIN_FREE_MB", str(DEFAULT_MIN_DISK_MB)))
    if free_mb is None:
        add_check(
            "disk_space",
            "warning",
            f"Could not determine free disk space for {probe_dir}.",
            "Verify at least 1 GB of free space is available before running or updating Canopy.",
        )
    elif free_mb < min_mb:
        add_check(
            "disk_space",
            "blocked",
            f"Low disk space ({free_mb} MB free). Canopy needs at least {min_mb} MB free for logs, history, and temporary files.",
            "Free disk space on this Mac before installing, updating, or downloading voice models.",
        )
    elif free_mb < DEFAULT_WARN_DISK_MB:
        add_check(
            "disk_space",
            "warning",
            f"Disk space is getting low ({free_mb} MB free; under {DEFAULT_WARN_DISK_MB // 1024} GB).",
            "Free disk space if you plan to download Whisper voice models (148 MB to 1.6 GB) or build Canopy from source.",
        )
    else:
        add_check(
            "disk_space",
            "ready",
            f"Sufficient free disk space ({free_mb} MB free).",
        )

    # 2. Missing bundled parts & wrong processor type (when app bundle exists or was requested)
    bundle = _discover_bundle(app_bundle)
    if bundle is not None:
        if not bundle.is_dir():
            add_check(
                "bundled_parts",
                "blocked",
                f"Canopy app bundle is missing at {bundle}.",
                "Install Canopy.app into /Applications or build it with ./scripts/bundle.sh.",
            )
        else:
            missing_parts: list[str] = []
            for rel in (
                "Contents/Info.plist",
                "Contents/MacOS/Canopy",
                "Contents/Resources/Canopy.icns",
                "Contents/Resources/hindi.gbnf",
                "Contents/Resources/Freefall-LICENSE.txt",
            ):
                if not (bundle / rel).exists():
                    missing_parts.append(rel)

            res_dir = bundle / "Contents" / "Resources"
            manifest_path = res_dir / "runtime-manifest.json"
            sums_path = res_dir / "SHA256SUMS"
            brain_dir = res_dir / "brain"
            py_dir = res_dir / "python"

            # Staged/self-contained builds must keep all staged runtime files;
            # unstaged developer builds (with none of these artifacts) stay valid.
            is_staged_build = any(p.exists() for p in (manifest_path, sums_path, brain_dir, py_dir))
            manifest_data: dict[str, Any] | None = None
            manifest_error: str | None = None
            if manifest_path.exists():
                if not manifest_path.is_file():
                    manifest_error = "runtime-manifest.json is not a regular file"
                else:
                    try:
                        parsed = json.loads(manifest_path.read_text(encoding="utf-8"))
                    except (OSError, UnicodeDecodeError, json.JSONDecodeError):
                        manifest_error = "runtime-manifest.json could not be parsed as valid JSON"
                    else:
                        if not isinstance(parsed, dict):
                            manifest_error = "runtime-manifest.json must be a JSON object"
                        else:
                            py_obj = parsed.get("python")
                            arch_val = parsed.get("architecture")
                            if py_obj is not None and not isinstance(py_obj, dict):
                                manifest_error = "runtime-manifest.json 'python' field must be a JSON object"
                            elif arch_val is not None and not isinstance(arch_val, str):
                                manifest_error = "runtime-manifest.json 'architecture' field must be a string"
                            else:
                                manifest_data = parsed

            if is_staged_build:
                for rel in (
                    "Contents/Resources/runtime-manifest.json",
                    "Contents/Resources/SHA256SUMS",
                    "Contents/Resources/brain/pyproject.toml",
                    "Contents/Resources/brain/src/canopy_brain/__init__.py",
                    "Contents/Resources/brain/src/canopy_brain/cli.py",
                ):
                    if not (bundle / rel).exists():
                        missing_parts.append(rel)

                py_declared_bundled = (
                    isinstance(manifest_data, dict)
                    and isinstance(manifest_data.get("python"), dict)
                    and manifest_data["python"].get("bundled") is True
                )

                if py_declared_bundled or py_dir.exists():
                    bundled_py = py_dir / "bin" / "python3"
                    if not (bundled_py.is_file() and os.access(bundled_py, os.X_OK)):
                        missing_parts.append("Contents/Resources/python/bin/python3")

            if missing_parts:
                add_check(
                    "bundled_parts",
                    "blocked",
                    f"Missing bundled parts in {bundle}: {', '.join(missing_parts)}.",
                    "Reinstall Canopy.app from a verified DMG or rebuild with ./scripts/bundle.sh.",
                )
            elif manifest_error is not None:
                add_check(
                    "bundled_parts",
                    "blocked",
                    f"Invalid runtime-manifest.json in {bundle}: {manifest_error}.",
                    "Re-stage Canopy.app with ./scripts/bundle-stage-runtime.sh or reinstall from a verified DMG.",
                )
            else:
                add_check(
                    "bundled_parts",
                    "ready",
                    f"Required app bundle files are present in {bundle}.",
                )

            # Processor type check (passive Mach-O header + manifest inspection)
            arch_mismatches: list[str] = []
            arch_checked: list[str] = []
            for rel in (
                "Contents/MacOS/Canopy",
                "Contents/MacOS/whisper-cli",
                "Contents/Resources/python/bin/python3",
            ):
                p = bundle / rel
                archs = _mach_o_archs(p)
                if archs:
                    arch_checked.append(f"{p.name}={','.join(archs)}")
                    if host_arch not in archs:
                        arch_mismatches.append(f"{p.name} ({', '.join(archs)})")

            if isinstance(manifest_data, dict):
                m_arch = manifest_data.get("architecture")
                py_obj = manifest_data.get("python")
                py_bundled = isinstance(py_obj, dict) and py_obj.get("bundled") is True
                if py_bundled and isinstance(m_arch, str) and m_arch and m_arch != host_arch:
                    arch_mismatches.append(f"staged Python runtime ({m_arch})")

            if arch_mismatches:
                add_check(
                    "processor_type",
                    "blocked",
                    f"Wrong processor type for this Mac ({host_arch}): {'; '.join(arch_mismatches)}.",
                    f"Use a Canopy build matching this Mac's processor ({host_arch}: Apple silicon arm64 vs Intel x86_64).",
                )
            elif arch_checked:
                add_check(
                    "processor_type",
                    "ready",
                    f"Processor architecture matches {host_arch} ({', '.join(arch_checked)}).",
                )

    # 3. Offline / no-internet posture (always offline, never probes network)
    planner_recipient = app_readiness.get("planner_recipient")
    if planner_recipient in ONLINE_RECIPIENTS and not app_readiness.get("local_only", False):
        add_check(
            "offline_mode",
            "ready",
            f"Selected planner ({planner_recipient}) requires internet when running model tasks; direct Mac commands still work offline without internet.",
        )
    else:
        add_check(
            "offline_mode",
            "ready",
            "Offline check passed. Direct Mac commands and local models work without internet.",
        )

    return checks, fixes


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="canopy-doctor",
        description="Read-only Canopy doctor combining app-owned readiness.json with terminal and environment checks.",
    )
    parser.add_argument("--json", action="store_true", help="Emit structured JSON report")
    parser.add_argument(
        "--readiness-path",
        type=Path,
        default=None,
        help="Path to Canopy.app readiness.json (default: ~/Library/Application Support/Canopy/readiness.json)",
    )
    parser.add_argument(
        "--stale-seconds",
        type=float,
        default=300.0,
        help="Seconds after which app readiness.json is marked stale (default: 300)",
    )
    parser.add_argument("--host", default="127.0.0.1", help="Loopback bind host to validate (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=8765, help="Unprivileged port to validate (default: 8765)")
    parser.add_argument("--app-bundle", type=Path, default=None, help="Optional path to Canopy.app for read-only bundle checks")
    parser.add_argument(
        "--target-arch",
        default=os.environ.get("CANOPY_HOST_ARCH") or platform.machine(),
        help="Expected processor architecture (default: host platform.machine())",
    )
    parser.add_argument(
        "--simulate-free-mb",
        type=int,
        default=None,
        help="Test hook: override detected free disk space in MB without touching disk.",
    )
    args = parser.parse_args(argv)

    try:
        from canopy_brain.doctor_readiness import (
            collect_combined_doctor_report,
            format_combined_doctor_report,
        )
    except ModuleNotFoundError as exc:
        msg = (
            f"Missing Python package '{exc.name}' for {sys.executable}. "
            "Run with the project environment (.venv/bin/python3 scripts/canopy-doctor.py) "
            "or a bundled Canopy Python runtime."
        )
        if args.json:
            print(json.dumps({
                "schema_version": 1,
                "status": "blocked",
                "error": "missing_python_dependency",
                "message": msg,
                "network_calls_made": False,
                "credentials_accessed": False,
            }, indent=2))
        else:
            print(f"[BLOCKED] missing_python_dependency: {msg}", file=sys.stderr)
        return 1

    report = collect_combined_doctor_report(
        readiness_path=args.readiness_path,
        stale_after_seconds=args.stale_seconds,
        host=args.host,
        port=args.port,
        app_bundle=args.app_bundle,
    )

    env_checks, env_fixes = _collect_environment_checks(
        app_bundle=args.app_bundle,
        readiness_path=args.readiness_path,
        app_readiness=report["app_readiness"],
        host_arch=args.target_arch,
        simulated_free_mb=args.simulate_free_mb,
    )
    report["environment_checks"] = env_checks
    report["offline_guidance"] = OFFLINE_GUIDANCE
    report["actionable_fixes"] = list(report.get("actionable_fixes") or []) + env_fixes

    env_statuses = {c["status"] for c in env_checks}
    if "blocked" in env_statuses:
        report["status"] = "blocked"
    elif "warning" in env_statuses and report["status"] == "ready":
        report["status"] = "warning"

    if args.json:
        print(json.dumps(report, indent=2))
    else:
        print(format_combined_doctor_report(report))
        print("")
        print("Environment checks (disk, bundled parts, processor type, offline mode):")
        for item in env_checks:
            print(f"  [{item['status'].upper()}] {item['id']}: {item['message']}")
            if item.get("remediation"):
                print(f"          fix: {item['remediation']}")
        print(f"  [INFO] offline: {OFFLINE_GUIDANCE}")
    return 1 if report["status"] == "blocked" else 0


if __name__ == "__main__":
    raise SystemExit(main())
