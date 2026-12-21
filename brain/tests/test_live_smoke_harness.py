"""Exercise the protocol-only launcher with simulated runners on loopback."""
import asyncio
from pathlib import Path
import runpy
import secrets
from types import SimpleNamespace
import unittest
from unittest.mock import AsyncMock, patch

import websockets

from canopy_brain.protocol import Envelope, make_owner_proof


class LiveSmokeHarnessTests(unittest.IsolatedAsyncioTestCase):
    async def test_protocol_cases_isolate_uncertain_writes(self):
        smoke = runpy.run_path(str(Path(__file__).resolve().parents[2] / "scripts" / "smoke-live.py"))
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
