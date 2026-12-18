"""Exercise Undo admission against an in-memory worker, without a listener."""
import asyncio

if __package__:
    from .test_voice_session import SPEECH, VoiceSessionFixture
else:
    from test_voice_session import SPEECH, VoiceSessionFixture
from canopy_brain.protocol import Envelope


class BusyUndoTests(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started", "task.request_id"]}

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
        placement_id = (await self.read("task.started")).data["request_id"]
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
            terminal = await self.read("task.updated")
            self.assertEqual(terminal.data["request_id"], placement_id)
            self.assertEqual(terminal.data["task"]["status"], "completed")
            await asyncio.wait_for(entered.wait(), 1)
            after = await rejected("after-receipt")
            self.assertEqual(after, "after-receipt")
            self.assertEqual(during, "during-placement")
            self.assertEqual([entry.cmd_id for entry in self.session.undo_stack], [placement])
        finally:
            release.set()

        await self.read("budget.update")
        self.submit("undo.request")
        undo_id = (await self.read("task.started")).data["request_id"]
        self.assertNotEqual(undo_id, placement_id)
        undo = (await self.read("action.execute")).data
        self.assertEqual(undo["args"]["position"], "undo:" + placement)
        self.assertTrue(undo["action_proof"])
        self.submit("ax.elements", cmd_id=undo["cmd_id"], active_app=app, elements=[])
        self.submit("action.result", cmd_id=undo["cmd_id"], ok=True, verified=True, evidence="Restored")
        terminal = await self.read("task.updated")
        self.assertEqual(terminal.data["request_id"], undo_id)
        self.assertEqual(terminal.data["task"]["status"], "verified")
        self.assertFalse(self.session.undo_stack)


class ReceiptOrderingTests(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True,
               "capabilities": ["task.started", "voice.observe", "task.request_id"]}

    async def test_old_voice_receipt_delayed_before_delivery(self):
        await self._check_old_voice(delivered=False)

    async def test_old_voice_receipt_delayed_after_delivery(self):
        await self._check_old_voice(delivered=True)

    async def _check_old_voice(self, delivered):
        await self.listen()
        app = "com.apple.TextEdit"
        self.submit("ax.elements", active_app=app, elements=[])
        self.submit("input.text.append", text="move TextEdit left")
        await self.read("task.started")
        placement = (await self.read("action.execute")).data["cmd_id"]
        self.submit("ax.elements", cmd_id=placement, active_app=app, elements=[])
        self.submit("action.result", cmd_id=placement, ok=True, verified=True,
                    evidence="AX position and size matched")
        await self.read("task.updated")
        await self.read("budget.update")

        self.feed(1)
        voice = (await self.read("ax.query")).data["request_id"]
        entered, resume, finished = asyncio.Event(), asyncio.Event(), asyncio.Event()
        send = self.socket.send

        async def delay_voice(wire):
            if Envelope.from_json(wire).type == "task.updated" and not entered.is_set():
                if delivered:
                    await send(wire)
                entered.set()
                await resume.wait()
                if not delivered:
                    await send(wire)
                finished.set()
            else:
                await send(wire)

        self.socket.send = delay_voice
        self.feed(2, SPEECH)
        try:
            await asyncio.wait_for(entered.wait(), 1)
            if delivered:
                prior = await self.read("task.updated")
            request = Envelope("undo.request", id="new-undo", session=self.sid)
            self.socket.inbox.put_nowait(request.to_json())
            started = await self.read("task.started")
            undo = (await self.read("action.execute")).data
            self.assertEqual(undo["args"]["position"], "undo:" + placement)
            owner = self.session.turn_mutation
            self.assertTrue(undo["action_proof"])
            self.assertEqual(owner[0], undo["cmd_id"])
        finally:
            resume.set()
        await asyncio.wait_for(finished.wait(), 1)
        if not delivered:
            prior = await self.read("task.updated")
        self.assertIs(self.session.turn_mutation, owner)
        self.assertEqual(started.data.get("request_id"), request.id)
        self.assertEqual(prior.data.get("request_id"), voice)
        self.submit("live.stop")
        terminal = await self.read("task.updated")
        self.assertEqual(terminal.data["request_id"], request.id)
        self.assertEqual(terminal.data["task"]["interrupted_cmd_id"], undo["cmd_id"])
        self.assertTrue(self.session.stopped)
        self.assertFalse(self.session.undo_stack)


class PreStartTests(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True,
               "capabilities": ["task.started", "task.request_id", "input.text.rejection_id"]}

    async def test_stop_queued_before_worker_runs(self):
        app = "com.apple.TextEdit"
        self.submit("ax.elements", active_app=app, elements=[])
        self.submit("input.text.append", text="move TextEdit left")
        await self.read("task.started")
        placement = (await self.read("action.execute")).data["cmd_id"]
        self.submit("ax.elements", cmd_id=placement, active_app=app, elements=[])
        self.submit("action.result", cmd_id=placement, ok=True, verified=True,
                    evidence="AX position and size matched")
        await self.read("task.updated")
        await self.read("budget.update")

        # Both packets are ready before the reader yields to the new worker.
        for request in (Envelope("input.text.append", {"text": "scroll down"}, session=self.sid),
                        Envelope("undo.request", session=self.sid)):
            self.socket.inbox.put_nowait(request.to_json())
            self.submit("live.stop")
            stopped = await self.read("task.updated")
            self.assertEqual(stopped.data["task"]["status"], "stopped")
            self.assertEqual(stopped.data["request_id"], request.id)
            await self.read("live.state")
            self.assertIsNone(self.session.turn_mutation)
            self.assertEqual([entry.cmd_id for entry in self.session.undo_stack], [placement])

        self.submit("undo.request")
        retry = (await self.read("task.started")).data["request_id"]
        self.assertNotEqual(retry, request.id)
        undo = (await self.read("action.execute")).data
        self.assertTrue(undo["action_proof"])
        self.assertEqual(undo["args"]["position"], "undo:" + placement)
        self.submit("ax.elements", cmd_id=undo["cmd_id"], active_app=app, elements=[])
        self.submit("action.result", cmd_id=undo["cmd_id"], ok=True, verified=True, evidence="Restored")
        terminal = await self.read("task.updated")
        self.assertEqual(terminal.data["request_id"], retry)
        self.assertEqual(terminal.data["task"]["status"], "verified")
        self.assertFalse(self.session.undo_stack)

    async def test_inactive_text_rejection_is_correlated(self):
        blank = Envelope("input.text.append", {"text": "  "}, session=self.sid)
        self.socket.inbox.put_nowait(blank.to_json())
        error = await self.read("error")
        self.assertEqual(error.data["code"], "inactive")
        self.assertEqual(error.data["request_id"], blank.id)

    async def test_busy_text_rejection_identifies_only_rejected_request(self):
        self.submit("input.text.append", text="scroll down")
        second = Envelope("input.text.append", {"text": "scroll up"}, session=self.sid)
        self.socket.inbox.put_nowait(second.to_json())
        error = await self.read("error")
        self.assertEqual(error.data["code"], "busy")
        self.assertEqual(error.data.get("request_id"), second.id)
        self.assertNotEqual((await self.read("task.started")).data["request_id"], second.id)
