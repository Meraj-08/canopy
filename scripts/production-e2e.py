#!/usr/bin/env python3
"""Run or verify Canopy.app's real microphone + screen + local-model E2E.

This harness never grants permissions, changes settings, supplies synthetic audio,
or stores audio/screens. Run ``preflight`` first. A full ``run`` requires a person
to speak the printed disposable phrase into the real microphone.
"""
from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import secrets
import signal
import subprocess
import sys
import time
import uuid

ROOT = Path(__file__).resolve().parents[1]
MARKER = ".canopy-production-e2e"
EXPECTED_BUNDLE = "com.apple.TextEdit"


def running_pids(name: str) -> set[int]:
    result = subprocess.run(["pgrep", "-x", name], text=True, capture_output=True)
    if result.returncode not in (0, 1):
        raise RuntimeError(f"could not inspect running {name} processes")
    return {int(row) for row in result.stdout.splitlines() if row.strip().isdigit()}


def prepare_workspace(path: Path, *, preflight: bool, timeout: int) -> tuple[Path, str]:
    path = path.expanduser().resolve()
    if path.exists() and any(path.iterdir()):
        raise RuntimeError("workspace must be a new or empty isolated directory")
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    run_id = uuid.uuid4()
    token = "Canopy" + secrets.token_hex(6)
    (path / MARKER).write_text(str(run_id), encoding="utf-8")
    (path / "target.txt").write_text(
        f"Disposable Canopy production E2E window.\nVisible token: {token}\n",
        encoding="utf-8",
    )
    config = {
        "schemaVersion": 1,
        "runID": str(run_id),
        "workspace": str(path),
        "evidencePath": str(path / "evidence.json"),
        "expectedTargetBundle": EXPECTED_BUNDLE,
        "disposableToken": token,
        "operatorPresent": not preflight,
        "preflightOnly": preflight,
        "timeoutSeconds": timeout,
    }
    config_path = path / "config.json"
    config_path.write_text(json.dumps(config, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return config_path, token


def validate_evidence(path: Path, *, require_live: bool) -> dict:
    evidence = json.loads(path.read_text(encoding="utf-8"))
    if evidence.get("schemaVersion") != 1:
        raise RuntimeError("unsupported or missing evidence schema")
    if evidence.get("provenance") != "production-real":
        raise RuntimeError("evidence is not labeled production-real")
    if evidence.get("fixtureSignals"):
        raise RuntimeError(f"fixture evidence rejected: {evidence['fixtureSignals']}")
    if evidence.get("blocker"):
        raise RuntimeError(evidence["blocker"])
    if require_live:
        required = (
            "plannerIsLocalNoCost", "microphonePermission", "screenPermission",
            "accessibilityPermission", "operatorPresent", "realMicrophoneStarted",
            "realScreenFrameCaptured", "disposableTokenObserved",
            "configuredPlannerObserved", "modelTurnObserved",
        )
        missing = [name for name in required if evidence.get(name) is not True]
        if evidence.get("outcome") != "passed" or evidence.get("appExecutable") != "Canopy" or missing:
            raise RuntimeError(f"real E2E evidence incomplete: {', '.join(missing) or evidence.get('outcome')}")
    elif evidence.get("outcome") != "preflightPassed":
        raise RuntimeError(f"preflight did not pass: {evidence.get('outcome')}")
    return evidence


def execute(args: argparse.Namespace, *, preflight: bool) -> int:
    app = args.app.expanduser().resolve()
    binary = app / "Contents" / "MacOS" / "Canopy"
    if not binary.is_file():
        raise RuntimeError(f"production app binary not found: {binary}")
    if running_pids("Canopy"):
        raise RuntimeError("Canopy is already running; quit it so the test cannot attach to unrelated state")
    if running_pids("TextEdit"):
        raise RuntimeError("TextEdit is already running; close it so no unrelated window can be shared")
    config, token = prepare_workspace(args.workspace, preflight=preflight, timeout=args.timeout)
    before = running_pids("TextEdit")
    subprocess.run(["open", "-n", "-a", "TextEdit", str(args.workspace.resolve() / "target.txt")], check=True)
    target_pid: int | None = None
    try:
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            created = running_pids("TextEdit") - before
            if len(created) == 1:
                target_pid = created.pop()
                break
            time.sleep(0.1)
        if target_pid is None:
            raise RuntimeError("could not identify the isolated TextEdit process")
        if not preflight:
            print("When Canopy shows Listening, speak exactly this disposable phrase:", flush=True)
            print(f"Canopy describe the visible disposable window and include {token}", flush=True)
        process = subprocess.run([str(binary), "--canopy-production-e2e", str(config)])
        evidence_path = args.workspace.resolve() / "evidence.json"
        if not evidence_path.is_file():
            raise RuntimeError(f"Canopy exited without evidence (status {process.returncode})")
        evidence = validate_evidence(evidence_path, require_live=not preflight)
        print(json.dumps({
            "outcome": evidence["outcome"],
            "provenance": evidence["provenance"],
            "plannerRoute": evidence.get("plannerRoute"),
            "evidence": str(evidence_path),
        }, sort_keys=True))
        return 0
    finally:
        if target_pid is not None:
            try:
                os.kill(target_pid, signal.SIGTERM)
            except ProcessLookupError:
                pass


def main() -> int:
    parser = argparse.ArgumentParser(allow_abbrev=False, description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)
    for command in ("preflight", "run"):
        child = subparsers.add_parser(command)
        child.add_argument("--app", type=Path, default=ROOT / "dist" / "Canopy.app")
        child.add_argument("--workspace", type=Path, required=True)
        child.add_argument("--timeout", type=int, default=120)
    check = subparsers.add_parser("check")
    check.add_argument("evidence", type=Path)
    check.add_argument("--preflight", action="store_true")
    args = parser.parse_args()
    try:
        if args.command == "check":
            validate_evidence(args.evidence, require_live=not args.preflight)
            print("evidence valid")
            return 0
        return execute(args, preflight=args.command == "preflight")
    except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as error:
        print(f"production E2E blocked: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
