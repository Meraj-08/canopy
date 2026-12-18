"""Exercise Undo admission against an in-memory worker, without a listener."""
import asyncio

if __package__:
    from .test_voice_session import VoiceSessionFixture
else:
    from test_voice_session import VoiceSessionFixture
from canopy_brain.protocol import Envelope


class BusyUndoTests(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started"]}

    async def test_busy_before_and_after_terminal_receipt(self):
        # Keep the worker alive after the controller would have become idle.
        entered, release = asyncio.Event(), asyncio.Event()
        send = self.socket.send

        async def hold_budget(wire):
            if Envelope.from_json(wire).type == "budget.update":
                entered.set()
                await release.wait()
            await send(wire)

        self.socket.send = hold_budget
        app = "com.apple.TextEdit"
        self.submit("ax.elements", active_app=app, elements=[])
        self.submit("input.text.append", text="move TextEdit left")
        await self.read("task.started")
        placement = (await self.read("action.execute")).data["cmd_id"]

        async def rejected(identifier):
            request = Envelope("undo.request", id=identifier, session=self.sid)
            self.socket.inbox.put_nowait(request.to_json())
            busy = await self.read("undo.result")
            self.assertEqual(busy.session, self.sid)
            self.assertEqual(busy.data["status"], "busy")
            return busy.data.get("request_id")

        try:
            during = await rejected("during-placement")
            self.assertEqual(self.session.desktop.pending[0], placement)
            self.submit("ax.elements", cmd_id=placement, active_app=app, elements=[])
            self.submit("action.result", cmd_id=placement, ok=True, verified=True,
                        evidence="AX position and size matched")
            self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")
            await asyncio.wait_for(entered.wait(), 1)
            after = await rejected("after-receipt")
            self.assertEqual(after, "after-receipt")
            self.assertEqual(during, "during-placement")
            self.assertEqual([entry.cmd_id for entry in self.session.undo_stack], [placement])
        finally:
            release.set()

        await self.read("budget.update")
        self.submit("undo.request")
        await self.read("task.started")
        undo = (await self.read("action.execute")).data
        self.assertEqual(undo["args"]["position"], "undo:" + placement)
        self.assertTrue(undo["action_proof"])
        self.submit("ax.elements", cmd_id=undo["cmd_id"], active_app=app, elements=[])
        self.submit("action.result", cmd_id=undo["cmd_id"], ok=True, verified=True, evidence="Restored")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "verified")
        self.assertFalse(self.session.undo_stack)
