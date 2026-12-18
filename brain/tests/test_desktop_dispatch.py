"""Protocol regressions using actual sockets, without a desktop or API key."""
import asyncio
import secrets
import sys
import unittest
from pathlib import Path

import websockets

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.protocol import Envelope, ExecutionMode, make_owner_proof
from canopy_brain.server import BrainSession, CanopyBrainServer


class DispatchTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.token = secrets.token_hex()
        self.server = CanopyBrainServer(owner_token=self.token, action_timeout=1)
        listener = await self.enterAsyncContext(websockets.serve(self.server.handle_connection, "127.0.0.1", 0))
        self.url = f"ws://127.0.0.1:{listener.sockets[0].getsockname()[1]}/v1/session"
        self.ws = await self.enterAsyncContext(websockets.connect(self.url))
        self.sid = None
        nonce = secrets.token_hex()
        self.hello = dict(mode="drive", drive_consent=True, owner_nonce=nonce,
                          owner_proof=make_owner_proof(self.token, nonce))
        await self.send("session.create", **self.hello)
        self.sid = (await self.receive("session.created")).session
        self.session = self.server.sessions[self.sid]
        await self.send("ax.elements", active_app="com.apple.TextEdit", elements=[])

    async def send(self, kind, **data):
        await self.ws.send(Envelope(kind, data, session=self.sid).to_json())

    async def receive(self, kind):
        event = Envelope.from_json(await asyncio.wait_for(self.ws.recv(), 2))
        self.assertEqual(event.type, kind, event.data)
        return event

    async def request(self, text="scroll down"):
        await self.send("input.text.append", text=text)
        return (await self.receive("action.execute")).data

    async def verified(self, action):
        await self.send("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                        evidence="AX scrollbar value changed")

    async def test_missing_result_never_completes(self):
        self.session.desktop.timeout = .08
        action = await self.request()
        self.assertEqual(action["kind"], "scroll")
        task = (await self.receive("task.updated")).data["task"]
        self.assertEqual((task["status"], task["commands_verified"]), ("timeout", 0))
        await self.receive("budget.update")
        await self.verified(action)
        await self.receive("error")

    async def test_id_scope_evidence_and_busy(self):
        action = await self.request("नीचे स्क्रॉल करो")
        self.assertEqual(action["permit"]["target_app"], "com.apple.TextEdit")
        await self.send("input.text.append", text="scroll up")
        self.assertEqual((await self.receive("error")).data["code"], "busy")
        await self.verified({"cmd_id": "unknown"})
        await self.receive("error")
        await self.ws.send(Envelope("action.result", {"cmd_id": action["cmd_id"]}).to_json())
        await self.receive("error")
        await self.verified(action)
        task = (await self.receive("task.updated")).data["task"]
        self.assertEqual((task["status"], task["commands_verified"]), ("completed", 1))
        await self.receive("budget.update")
        await self.verified(action)
        await self.receive("error")

    async def test_no_guess_after_uncertain_effect(self):
        action = await self.request("Open TextEdit left and Safari right")
        await self.send("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence=" ")
        task = (await self.receive("task.updated")).data["task"]
        self.assertEqual(task["status"], "unverified")
        self.assertEqual(task["commands_dispatched"], 1)

    async def test_stop_preempts_wait_and_disconnect_cleans_up(self):
        await self.request()
        await self.send("task.dismiss")
        self.assertEqual((await self.receive("task.updated")).data["task"]["status"], "stopped")
        self.assertIsNone(self.session.desktop.pending)
        await self.send("input.text.append", text="scroll down")
        await self.receive("error")
        await self.ws.close()
        for _ in range(20):
            if not self.server.sessions:
                break
            await asyncio.sleep(.01)
        self.assertFalse(self.server.sessions)

    async def test_owner_proof_cannot_be_replayed(self):
        async with websockets.connect(self.url) as peer:
            await peer.send(Envelope("session.create", self.hello).to_json())
            self.assertEqual(Envelope.from_json(await peer.recv()).data["code"], "unauthorized")

    async def test_no_driver_and_preview_are_not_success(self):
        for mode, status in [(ExecutionMode.DRY_RUN, "preview"), (ExecutionMode.DRIVE, "unavailable")]:
            session = BrainSession(mode=mode, drive_consent=True)
            outcome = await session.run_task("Open Calculator")
            self.assertEqual(outcome["task"]["status"], status)
            self.assertEqual(outcome["task"]["commands_dispatched"], 0)

    async def test_failed_action_stops_plan(self):
        action = await self.request("Open TextEdit left and Safari right")
        await self.send("action.result", cmd_id=action["cmd_id"], ok=False, message="Application changed")
        self.assertEqual((await self.receive("task.updated")).data["task"]["status"], "failed")

    async def test_bilingual_launch_sequence_requires_fresh_target(self):
        action = await self.request("open Calculator फिर टेक्स्ट एडिट खोलो")
        self.assertEqual(action["args"]["target"], "Calculator")
        await self.verified(action)
        task = (await self.receive("task.updated")).data["task"]
        self.assertEqual(task["status"], "stale")
        self.assertEqual(task["commands_dispatched"], 1)

    async def test_typing_is_literal_and_never_a_command_chain(self):
        text = "hello then open Calculator फिर नोट्स खोलो"
        action = await self.request(f'type "{text}"')
        self.assertEqual(action["args"]["text"], text)
        await self.verified(action)
        task = (await self.receive("task.updated")).data["task"]
        # This legacy socket provided neither correlated AX nor editor proof.
        self.assertEqual((task["status"], task["commands_verified"]), ("unverified", 0))
        self.assertEqual(task["commands_dispatched"], 1)
