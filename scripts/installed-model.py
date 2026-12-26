#!/usr/bin/env python3
"""Check installed Canopy and local planners without launching anything, or opt into a text trial."""
from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import os
from pathlib import Path
import plistlib
import re
import secrets
import subprocess
import tempfile
import time
from xml.parsers.expat import ExpatError

FLAG = "--canopy-installed-model-trial-v1"
PORTS = {"ollama": 11434, "lmstudio": 1234, "vllm": 8000}
INSTALLS = (Path.home() / "Applications/Canopy.app", Path("/Applications/Canopy.app"))
BINARY = "Contents/MacOS/Canopy"
MODULE = "Contents/Resources/brain/src/canopy_brain/installed_trial.py"
PYTHON = "Contents/Resources/python/bin/python3"


def inspect_app(app: Path) -> dict:
    if not app.is_dir():
        return {"blocker": "bundle missing"}
    try:
        with (app / "Contents/Info.plist").open("rb") as stream:
            info = plistlib.load(stream)
        if (not isinstance(info, dict) or app.name != "Canopy.app"
                or info.get("CFBundleIdentifier") != "dev.canopy.Canopy"
                or info.get("CFBundleExecutable") != "Canopy"):
            return {"blocker": "unexpected app identity"}
        for relative in (BINARY, MODULE, PYTHON):
            path = app / relative
            if not path.is_file() or not path.resolve().is_relative_to(app.resolve()):
                return {"blocker": f"missing or external {relative}"}
            if relative != MODULE and not os.access(path, os.X_OK):
                return {"blocker": f"not executable: {relative}"}
        binary = (app / BINARY).read_bytes()
        # Older apps ignore unknown arguments and could start the normal UI.
        if FLAG.encode() not in binary:
            return {"blocker": "binary lacks the headless trial entry point"}
        lib = app / "Contents/Resources/python/lib"
        for package in ("httpx", "websockets"):
            if not any(path.is_file() and path.resolve().is_relative_to(app.resolve())
                       for path in lib.glob(f"python3.*/site-packages/{package}/__init__.py")):
                return {"blocker": f"missing bundled Python package: {package}"}
        check = subprocess.run(
            ["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)],
            capture_output=True, timeout=20, env={"PATH": "/usr/bin:/bin"},
        )
        if check.returncode:
            return {"blocker": "code signature verification failed"}
        signature = subprocess.run(
            ["/usr/bin/codesign", "--display", "--verbose=2", str(app)],
            capture_output=True, timeout=10, env={"PATH": "/usr/bin:/bin"},
        )
        if signature.returncode:
            return {"blocker": "cannot identify signature"}
        signing = "other"
        if b"Signature=adhoc" in signature.stderr:
            signing = "ad-hoc"
        elif b"Authority=Developer ID Application:" in signature.stderr:
            signing = "developer-id"
        return {"version": info.get("CFBundleShortVersionString"), "build": info.get("CFBundleVersion"),
                "signing": signing,
                "executableSHA256": hashlib.sha256(binary).hexdigest()}
    except (ExpatError, plistlib.InvalidFileException):
        return {"blocker": "invalid Info.plist"}
    except (OSError, ValueError, RuntimeError, subprocess.TimeoutExpired):
        return {"blocker": "cannot inspect bundle or verify signature"}


def eligible(model: object) -> bool:
    return (isinstance(model, str) and "cloud" not in model.lower()
            and re.fullmatch(r"[\w./:-]{1,160}", model, re.ASCII) is not None)


def discover(port: int, selected: str | None) -> dict:
    # Direct numeric loopback connection. No proxy, credentials or redirects.
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
    try:
        connection.request("GET", "/v1/models")
        response = connection.getresponse()
        if response.status != 200:
            return {"blocker": f"model list returned HTTP {response.status}"}
        raw = response.read(1_048_577)
        if len(raw) > 1_048_576:
            return {"blocker": "model list too large"}
        data = json.loads(raw)["data"]
        if not isinstance(data, list):
            return {"blocker": "invalid model list"}
        models = {row["id"] for row in data if isinstance(row, dict) and eligible(row.get("id"))}
        if not models:
            return {"blocker": "no eligible local model listed"}
        if selected is not None and selected not in models:
            return {"blocker": "requested model not listed"}
        return {"eligibleCount": len(models)}
    except (OSError, http.client.HTTPException):
        return {"blocker": "model list unavailable"}
    except (ValueError, TypeError, KeyError, RecursionError):
        return {"blocker": "invalid model list"}
    finally:
        connection.close()


def run_trial(app: Path, planner: str) -> dict:
    left, right = (secrets.token_hex(4).upper() for _ in range(2))
    request = {"planner": planner, "left": left, "right": right, "confirmLocalOnly": True}
    with tempfile.TemporaryDirectory(prefix="canopy-installed-") as workspace:
        start = time.monotonic()
        with tempfile.TemporaryFile(dir=workspace) as output:
            process = subprocess.run(
                [str(app / BINARY), FLAG], cwd=workspace,
                env={"PATH": "/usr/bin:/bin", "HOME": workspace, "TMPDIR": workspace},
                input=json.dumps(request).encode(), stdout=output, stderr=subprocess.DEVNULL, timeout=75,
            )
            if process.returncode:
                raise RuntimeError("bundled planner trial failed")
            output.seek(0)
            try:
                data = output.read(1025)
                if len(data) > 1024:
                    raise ValueError
                receipt = json.loads(data)
            except (ValueError, RecursionError):
                raise RuntimeError("invalid trial receipt") from None
        if receipt != {"planner": planner, "value": f"{right}-{left}"}:
            raise RuntimeError("planner or disposable text mismatch")
        return {"outcome": "passed", "planner": planner, "task": "reverse-two-codes",
                "elapsedMs": round((time.monotonic() - start) * 1000)}


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, allow_abbrev=False)
    parser.add_argument("command", choices=("preflight", "run"))
    parser.add_argument("--app", type=Path, help="Installed Canopy.app (defaults to user then system Applications)")
    parser.add_argument("--planner", help="Exact vendor:model from a local server")
    parser.add_argument("--confirm-local-only", action="store_true",
                        help="Confirm downloaded weights, cloud disabled, no forwarding or paid calls")
    args = parser.parse_args(argv)
    if args.command == "run" and not (args.planner and args.confirm_local_only):
        parser.error("run requires --planner and --confirm-local-only")
    route, _, model = (args.planner or "").partition(":")
    if args.planner is not None and (route not in PORTS or not eligible(model)):
        parser.error("choose ollama, lmstudio or vllm and an exact local model")
    app = (args.app.expanduser().absolute() if args.app else
           next((path for path in INSTALLS if path.exists()), INSTALLS[0]))
    bundle = inspect_app(app)
    servers = {vendor: {"port": port, **discover(port, model or None)}
               for vendor, port in PORTS.items() if not route or vendor == route}
    report = {"schemaVersion": 1, "mode": args.command, "surface": "headless-local-text",
              "app": str(app), "location": "applications" if app in INSTALLS else "custom",
              "bundle": bundle, "servers": servers, "outcome": "blocked"}
    if "blocker" not in bundle and any("blocker" not in entry for entry in servers.values()):
        if args.command == "preflight":
            report["outcome"] = "ready"
        else:
            try:
                report.update(run_trial(app, args.planner))
            except subprocess.TimeoutExpired:
                report["blocker"] = "installed trial timed out"
            except OSError:
                report["blocker"] = "could not launch isolated installed trial"
            except RuntimeError as error:
                report["blocker"] = str(error)
    print(json.dumps(report, sort_keys=True))
    return 2 if report["outcome"] == "blocked" else 0


if __name__ == "__main__":
    raise SystemExit(main())
