"""Exercise the protocol-only launcher with simulated runners on loopback."""
import asyncio
import contextlib
import io
from pathlib import Path
import runpy
import secrets
import sys
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, patch

import websockets

from canopy_brain.protocol import Envelope, make_owner_proof


ROOT = Path(__file__).resolve().parents[2]
SCRIPT = ROOT / "scripts" / "smoke-live.py"


class SmokeLauncherTests(unittest.TestCase):
    def test_no_implicit_or_retired_desktop_mode(self):
        smoke = runpy.run_path(str(SCRIPT))
        for args in ([], ["--textedit-app"], ["--native-app"], ["--review-app"], ["--local-loop"],
                     ["--launch-only"], ["--loop"], ["--voice-only", "en"], ["--model", "fixture"],
                     ["--visual-model", "fixture"], ["--protocol-only", "--delivery-only"]):
            with self.subTest(args=args), patch.object(sys, "argv", [str(SCRIPT), *args]), \
                    contextlib.redirect_stderr(io.StringIO()), patch("subprocess.run") as run, \
                    patch("subprocess.call") as call:
                with self.assertRaises(SystemExit) as error:
                    smoke["main"]()
                self.assertEqual(error.exception.code, 2)
                run.assert_not_called()
                call.assert_not_called()

    def test_protocol_compiles_only_client_and_fixture(self):
        smoke = runpy.run_path(str(SCRIPT))
        with patch.object(sys, "argv", [str(SCRIPT), "--protocol-only"]), \
                patch("subprocess.run") as build, \
                patch.dict(smoke["main"].__globals__, exercise=AsyncMock(return_value=0)):
            self.assertEqual(smoke["main"](), 0)
        build.assert_called_once()
        command = build.call_args.args[0]
        sources = [path for path in command if str(path).endswith(".swift")]
        self.assertEqual(sources, sorted((ROOT / "Sources/CanopyBrainClient").rglob("*.swift"))
                         + [ROOT / "scripts/ProtocolSmoke.swift"])


class LiveSmokeHarnessTests(unittest.IsolatedAsyncioTestCase):
    async def test_protocol_cases_isolate_uncertain_writes(self):
        smoke = runpy.run_path(str(SCRIPT))
        sessions = []
        cases = {
            "protocol-en": ("type Canopy", "Canopy"),
            "protocol-hi": ("लिखो नमस्ते", "नमस्ते"),
        }
        runner = Path("simulated-smoke-runner")

        async def start(path, port, case, *, env):
            self.assertEqual(path, runner)
            self.assertIn(case, cases)

            async def wait():
                request, payload = cases[case]
                async with websockets.connect(f"ws://127.0.0.1:{port}/v1/session") as socket:
                    sid = None

                    async def send(kind, **data):
                        await socket.send(Envelope(kind, data, session=sid).to_json())

                    async def read(expected):
                        event = Envelope.from_json(await asyncio.wait_for(socket.recv(), 2))
                        self.assertEqual(event.type, expected)
                        return event

                    app = "com.apple.TextEdit"
                    nonce = secrets.token_hex(16)
                    await send("session.create", mode="background", target_app=app, owner_nonce=nonce,
                               owner_proof=make_owner_proof(env["CANOPY_OWNER_TOKEN"], nonce))
                    sid = (await read("session.created")).session
                    sessions.append(sid)
                    await send("ax.elements", active_app=app, elements=[dict(
                        ref=1, role="AXTextArea", label="Test", frame=[0, 0, 100, 100], focused=True)])
                    await send("input.text.append", text=request)
                    action = (await read("action.execute")).data
                    self.assertEqual(action["args"]["text"], payload)
                    self.assertEqual(action["permit"]["target_app"], app)
                    self.assertTrue(action["action_proof"])
                    await send("action.result", cmd_id=action["cmd_id"], ok=True, verified=False)
                    self.assertEqual((await read("task.updated")).data["task"]["status"], "unverified")
                    await read("budget.update")
                    await send("input.text.append", text=request)
                    self.assertEqual((await read("task.updated")).data["task"]["status"], "handoff")
                return 0

            return SimpleNamespace(wait=wait, returncode=0)

        with patch.object(asyncio, "create_subprocess_exec", new=AsyncMock(side_effect=start)) as launch:
            self.assertEqual(await smoke["exercise"](runner, "protocol"), 0)
        self.assertEqual([call.args[2] for call in launch.await_args_list], list(cases))
        self.assertEqual(len(set(sessions)), 2)
