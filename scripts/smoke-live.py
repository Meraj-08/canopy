#!/usr/bin/env python3
"""Check the Swift client against a private, local Python brain. Needs no macOS permission.

Run with Python 3.11+ and the brain's runtime dependencies on a Mac.
--protocol-only deliberately withholds execution evidence without opening apps.
--delivery-only runs the existing TextEdit delivery test, which only opens a private draft.

Anything that reads or controls another app is checked in Canopy.app itself, through its normal
approvals. See docs/act-guide-watch/RUN-GUIDE.md. No other app may ask for that access.
"""
from __future__ import annotations

import argparse
import asyncio
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def delivery_only() -> int:
    plugins = Path(subprocess.check_output(["xcode-select", "-p"], text=True).strip())
    plugins /= "usr/lib/swift/host/plugins/testing"
    command = ["swift", "test", "--filter", "realTextEdit"]
    if plugins.is_dir():
        command.extend(["-Xswiftc", "-plugin-path", "-Xswiftc", str(plugins)])
    return subprocess.call(command, cwd=ROOT, env={**os.environ, "CANOPY_DOCUMENT_TEST": "1"})


async def exercise(runner: Path, scenario: str) -> int:
    sys.path.insert(0, str(ROOT / "brain" / "src"))
    import websockets
    from canopy_brain.server import CanopyBrainServer

    token = secrets.token_hex(32)
    brain = CanopyBrainServer(owner_token=token)
    async with websockets.serve(brain.handle_connection, "127.0.0.1", 0) as listener:
        port = listener.sockets[0].getsockname()[1]
        # Each synthetic write ends without readback and fences that session.
        # Run each case in a disposable connection to the same local server.
        for case in (f"{scenario}-en", f"{scenario}-hi"):
            child = await asyncio.create_subprocess_exec(
                runner, str(port), case,
                env={**os.environ, "CANOPY_OWNER_TOKEN": token},
            )
            try:
                code = await asyncio.wait_for(child.wait(), timeout=45)
            finally:
                if child.returncode is None:
                    child.kill()
                    await child.wait()
            if code:
                return code
        return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--protocol-only", action="store_true")
    mode.add_argument("--delivery-only", action="store_true")
    if parser.parse_args().delivery_only:
        return delivery_only()
    with tempfile.TemporaryDirectory(prefix="canopy-smoke-") as work:
        runner = Path(work) / "protocol-smoke"
        subprocess.run([
            "swiftc", "-swift-version", "6", "-package-name", "Canopy", "-parse-as-library",
            *sorted((ROOT / "Sources/CanopyBrainClient").glob("*.swift")),
            ROOT / "scripts/ProtocolSmoke.swift", "-o", runner,
        ], check=True)
        return asyncio.run(exercise(runner, "protocol"))


if __name__ == "__main__":
    raise SystemExit(main())
