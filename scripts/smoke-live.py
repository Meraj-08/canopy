#!/usr/bin/env python3
"""Exercise the Swift client against a private, local Python brain.

Run with Python 3.11+ and the brain's runtime dependencies on a Mac.
Default mode opens an isolated TextEdit document and checks AX readback.
--textedit-app uses the Accessibility-approved dist/CanopyLiveSmoke.app.
--native-app tests reversible placement and background keyboard selection on the approved bundle.
--review-app asks the user to approve literal test text in an isolated TextEdit draft.
--visual-model VENDOR:MODEL sends a randomized synthetic card, no screen or microphone capture.
--protocol-only deliberately withholds execution evidence without opening apps.
--local-loop checks a single bilingual request across Calculator and TextEdit.
--model VENDOR:MODEL uses a real planner on app identities only, without screenshots.
--loop verifies a scripted planner over four real desktop actions in one task.
--launch-only checks Calculator and TextEdit foreground identity in Drive mode.
--voice-only en|hi synthesizes speech locally and verifies Calculator activation.
--delivery-only runs the existing TextEdit delivery test without requiring AX.
These modes are separate so inability to exercise AX never counts as success.
"""
from __future__ import annotations

import argparse
import asyncio
import json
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


async def exercise(runner: Path, scenario: str, model: str | None = None) -> int:
    sys.path.insert(0, str(ROOT / "brain" / "src"))
    import websockets
    from canopy_brain.server import CanopyBrainServer

    token = secrets.token_hex(32)
    class FixtureServer(CanopyBrainServer):
        def _create(self, data, websocket):
            session, reply = super()._create(data, websocket)

            async def plan(*, prompt, **_):
                # Test the planner boundary without a model key or sharing any screen data.
                observation = json.loads(prompt)
                if "receipts" in observation:
                    if len(observation["receipts"]) != 4:
                        raise RuntimeError("missing receipts")
                    return "fixture:local", ["complete"], 0
                history = observation["feedback"]
                if history and (history[-1]["status"] != "verified" or not history[-1]["evidence"]):
                    raise RuntimeError("missing verification")
                steps = [
                    (None, "open Calculator"),
                    ("com.apple.calculator", "verify com.apple.calculator"),
                    ("com.apple.calculator", "open TextEdit"),
                    ("com.apple.TextEdit", "verify com.apple.TextEdit"),
                    ("com.apple.TextEdit", "done verified"),
                ]
                expected, line = steps[len(history)]
                if expected and observation["app"] != expected:
                    raise RuntimeError("unexpected application")
                return "fixture:local", [line], 0

            session.router.stream_plan = plan
            return session, reply

    from canopy_brain.providers import parse_provider_spec
    providers = [parse_provider_spec(model)] if model else None
    brain = (FixtureServer if scenario == "loop" else CanopyBrainServer)(
        owner_token=token, providers=providers)
    async with websockets.serve(brain.handle_connection, "127.0.0.1", 0) as listener:
        port = listener.sockets[0].getsockname()[1]
        if scenario in ("textedit-app", "native-app", "review-app"):
            # Launch Services attributes Accessibility to the approved helper.
            # open -W does not propagate the app's exit code. Require both receipts.
            with tempfile.TemporaryDirectory(prefix="canopy-ax-") as work:
                report = Path(work) / "report"
                report.touch(mode=0o600)
                launcher = await asyncio.create_subprocess_exec(
                    "/usr/bin/open", "-n", "-W", "--stdout", report, "--stderr", report,
                    "--env", "CANOPY_OWNER_TOKEN=" + token, runner, "--args", str(port), scenario.removesuffix("-app"),
                )
                try:
                    code = await asyncio.wait_for(launcher.wait(), 50)
                finally:
                    if launcher.returncode is None:
                        launcher.kill()
                        await launcher.wait()
                lines = report.read_text().splitlines()
                for line in lines:
                    print(line)
                expected = ["PASS: type Canopy → completed (TextEdit AX)",
                            "PASS: लिखो नमस्ते → completed (TextEdit AX)"]
                if scenario == "native-app":
                    expected = ["PASS: TextEdit AX window placement and verified undo",
                                "PASS: background English and Hindi editing and selection with Calculator frontmost"]
                elif scenario == "review-app":
                    expected = ["PASS: TextEdit approved edit"]
                return int(code != 0 or [line for line in lines if line.startswith("PASS:")] != expected
                           or any("Live smoke failed:" in line for line in lines))
        # Each synthetic write ends without readback and fences that session.
        # Run each case in a disposable connection to the same local server.
        cases = ("protocol-en", "protocol-hi") if scenario == "protocol" else (scenario,)
        for case in cases:
            child = await asyncio.create_subprocess_exec(
                runner, str(port), case,
                env={**os.environ, "CANOPY_OWNER_TOKEN": token},
            )
            try:
                code = await asyncio.wait_for(child.wait(), timeout=105 if model else 45)
            finally:
                if child.returncode is None:
                    child.kill()
                    await child.wait()
            if code:
                return code
        return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--textedit-app", action="store_true")
    mode.add_argument("--native-app", action="store_true")
    mode.add_argument("--review-app", action="store_true")
    mode.add_argument("--visual-model", metavar="VENDOR:MODEL")
    mode.add_argument("--protocol-only", dest="scenario", action="store_const", const="protocol")
    mode.add_argument("--launch-only", dest="scenario", action="store_const", const="launch")
    mode.add_argument("--local-loop", dest="scenario", action="store_const", const="local")
    mode.add_argument("--model", metavar="VENDOR:MODEL")
    mode.add_argument("--loop", dest="scenario", action="store_const", const="loop")
    mode.add_argument("--voice-only", choices=("en", "hi"))
    mode.add_argument("--delivery-only", action="store_true")
    args = parser.parse_args()
    if args.textedit_app or args.native_app or args.review_app:
        app = ROOT / "dist/CanopyLiveSmoke.app"
        if not app.is_dir():
            parser.error("Build and authorize dist/CanopyLiveSmoke.app first")
        scenario = "native-app" if args.native_app else "review-app" if args.review_app else "textedit-app"
        return asyncio.run(exercise(app, scenario))
    if args.delivery_only:
        return delivery_only()
    with tempfile.TemporaryDirectory(prefix="canopy-live-") as work:
        if args.voice_only:
            args.scenario = "voice"
            voice, phrase = ("Samantha", "Open Calculator.") if args.voice_only == "en" else ("Lekha", "कैलकुलेटर खोलो।")
            aiff, pcm = Path(work)/"speech.aiff", Path(work)/"speech.pcm"
            subprocess.run(["say", "-v", voice, "-r", "155", "-o", aiff, phrase], check=True)
            subprocess.run(["ffmpeg", "-v", "error", "-i", aiff, "-ar", "24000", "-ac", "1",
                            "-f", "s16le", pcm], check=True)
        if args.voice_only or args.visual_model:
            bundle = ROOT/"dist/Canopy.app/Contents"
            os.environ["CANOPY_STT"] = "local"
            if args.voice_only:
                os.environ["CANOPY_SMOKE_PCM"] = str(pcm)
                os.environ["CANOPY_SMOKE_LANG"] = args.voice_only
            os.environ.setdefault("CANOPY_WHISPER_BIN", str(bundle/"MacOS/whisper-cli"))
            os.environ.setdefault("CANOPY_WHISPER_MODEL", str(bundle/"Resources/ggml-base.bin"))
        runner = Path(work) / "CanopyLiveSmoke"
        sources = sorted((ROOT / "Sources" / "CanopyBrainClient").glob("*.swift"))
        subprocess.run([
            "swiftc", "-swift-version", "6", "-package-name", "Canopy", "-parse-as-library",
            *sources, ROOT / "Sources/Canopy/EditReviewPanel.swift",
            *sorted((ROOT / "scripts").glob("*Smoke.swift")), "-o", runner,
        ], check=True)
        if args.visual_model:
            return asyncio.run(exercise(runner, "visual", args.visual_model))
        return asyncio.run(exercise(runner, "model" if args.model else args.scenario or "textedit", args.model))


if __name__ == "__main__":
    raise SystemExit(main())
