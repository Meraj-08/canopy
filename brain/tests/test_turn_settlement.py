"""Exercise the real reader, worker, voice callback and terminal sends in memory."""
import asyncio

if __package__:
    from .test_interrupted_actions import SuspendedReceipt
    from .test_voice_session import VoiceSessionFixture, SPEECH
else:
    from test_interrupted_actions import SuspendedReceipt
    from test_voice_session import VoiceSessionFixture, SPEECH


class TurnSettlement(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True,
               "capabilities": ["task.started", "voice.observe", "task.settled"]}
    app = "com.apple.TextEdit"

    async def scroll(self):
        self.submit("ax.elements", active_app=self.app, elements=[{"ref": 1, "role": "AXButton"}])
        self.submit("input.text.append", text="scroll down")
        start = await self.read("task.started")
        action = await self.read("action.execute")
        cmd = action.data["cmd_id"]
        self.submit("ax.elements", active_app=self.app, elements=[], cmd_id=cmd)
        self.submit("action.result", cmd_id=cmd, ok=True, verified=True, evidence="AX moved")
        return start, await self.read("task.updated"), cmd

    async def test_signed_undo_after_settlement(self):
        self.submit("ax.elements", active_app=self.app, elements=[])
        self.submit("input.text.append", text="move TextEdit left")
        turns = set()
        for position, status in [("left", "completed"), ("undo", "verified")]:
            if position == "undo":
                self.submit("undo.request")
            turn = (await self.read("task.started")).data["turn_id"]
            self.assertNotIn(turn, turns)
            turns.add(turn)
            action = (await self.read("action.execute")).data
            self.assertEqual(action["args"]["position"], position)
            self.assertEqual(action["permit"]["session_id"], self.sid)
            self.assertEqual(action["permit"]["cmd_id"], action["cmd_id"])
            self.assertTrue(action["action_proof"])
            self.submit("ax.elements", cmd_id=action["cmd_id"], active_app=self.app, elements=[])
            self.submit("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                        evidence="AX position and size matched")
            outcome = await self.read("task.updated")
            self.assertEqual(outcome.data["turn_id"], turn)
            self.assertEqual(outcome.data["task"]["status"], status)
            await self.read("budget.update")
            self.assertEqual((await self.read("task.settled")).data["turn_id"], turn)
        self.assertFalse(self.session.undo_stack)

    async def test_undo_between_outcome_and_settlement(self):
        gate = SuspendedReceipt(self.socket, "budget.update", False)
        start, outcome, cmd = await self.scroll()
        await asyncio.wait_for(gate.entered.wait(), 1)
        self.submit("undo.request")
        self.assertEqual((await self.read("undo.result")).data["status"], "busy")
        self.assertIsNotNone(self.session.turn_mutation)
        self.assertEqual(self.session.turn_mutation[0], cmd)
        gate.resume.set()
        await self.read("budget.update")
        settled = await self.read("task.settled")
        turn = start.data["turn_id"]
        self.assertTrue(turn)
        self.assertEqual(outcome.data["turn_id"], turn)
        self.assertEqual(settled.data, {"turn_id": turn})
        self.assertIsNone(self.session.turn_mutation)
        self.submit("undo.request")
        undo = (await self.read("task.started")).data["turn_id"]
        self.assertNotEqual(undo, turn)
        self.assertEqual((await self.read("task.updated")).data["turn_id"], undo)
        await self.read("budget.update")
        self.assertEqual((await self.read("task.settled")).data["turn_id"], undo)

    async def test_lost_confirmation_retires_and_rejects_late_packets(self):
        gate = SuspendedReceipt(self.socket, "task.settled", False)
        closed = asyncio.Event()
        self.socket.close.side_effect = closed.set
        _, _, cmd = await self.scroll()
        await self.read("budget.update")
        await asyncio.wait_for(gate.entered.wait(), 1)
        gate.fail = True
        gate.resume.set()
        await asyncio.wait_for(closed.wait(), 1)
        self.assertEqual(self.session.interrupted_cmd_id, cmd)
        self.assertFalse(self.session.undo_stack)
        self.assertIsNone(self.session.active_app)
        self.submit("ax.elements", active_app=self.app, elements=[], cmd_id=cmd)
        self.submit("action.result", cmd_id=cmd, ok=True, verified=True, evidence="late")
        self.submit("undo.request")
        for code in ("unexpected_observation", "unexpected_result", "inactive"):
            self.assertEqual((await self.read("error")).data["code"], code)
        self.assertEqual(gate.attempts, ["task.updated"])

    async def test_delayed_voice_outcome_owns_only_its_query(self):
        await self.listen()
        self.feed(1)
        query = (await self.read("ax.query")).data["request_id"]
        gate = SuspendedReceipt(self.socket, "task.updated", False)
        self.feed(2, SPEECH)
        await asyncio.wait_for(gate.entered.wait(), 1)
        self.submit("input.text.append", text="scroll down")
        self.assertEqual((await self.read("error")).data["code"], "busy")
        gate.resume.set()
        self.assertEqual((await self.read("task.updated")).data["turn_id"], query)
        self.assertEqual((await self.read("task.settled")).data["turn_id"], query)
        start, outcome, _ = await self.scroll()
        self.assertNotEqual(start.data["turn_id"], query)
        self.assertEqual(start.data["turn_id"], outcome.data["turn_id"])
        await self.read("budget.update")
        self.assertEqual((await self.read("task.settled")).data["turn_id"], start.data["turn_id"])

    async def test_repeated_dismissal_after_completion_has_no_second_outcome(self):
        await self.scroll()
        await self.read("budget.update")
        self.submit("task.dismiss")
        self.submit("task.dismiss")
        await self.disconnect()
        remaining = []
        while not self.socket.sent.empty():
            remaining.append(self.socket.sent.get_nowait().type)
        self.assertNotIn("task.updated", remaining)

    async def test_cancellation_while_confirmation_is_suspended(self):
        gate = SuspendedReceipt(self.socket, "task.settled", False)
        _, _, cmd = await self.scroll()
        await self.read("budget.update")
        await asyncio.wait_for(gate.entered.wait(), 1)
        self.submit("live.stop")
        await self.disconnect()
        self.assertEqual(gate.attempts, ["task.updated"])
        self.socket.close.assert_awaited_once()
        self.assertEqual(self.session.interrupted_cmd_id, cmd)
        self.assertTrue(self.session.stopped)
        self.assertTrue(self.socket.sent.empty())

    async def test_timeout_with_no_confirmation(self):
        self.server.SETTLEMENT_TIMEOUT = 0
        gate = SuspendedReceipt(self.socket, "task.settled", False)
        closed = asyncio.Event()
        self.socket.close.side_effect = closed.set
        _, _, cmd = await self.scroll()
        await self.read("budget.update")
        await asyncio.wait_for(closed.wait(), 1)
        self.assertTrue(gate.entered.is_set())
        self.assertEqual(self.session.interrupted_cmd_id, cmd)
        self.assertEqual(gate.attempts, ["task.updated"])

    async def test_repeated_dismissal_during_action(self):
        self.submit("ax.elements", active_app=self.app, elements=[])
        self.submit("input.text.append", text="scroll down")
        turn = (await self.read("task.started")).data["turn_id"]
        action = await self.read("action.execute")
        self.submit("task.dismiss")
        self.submit("task.dismiss")
        outcome = await self.read("task.updated")
        self.assertEqual(outcome.data["turn_id"], turn)
        self.assertEqual(outcome.data["task"]["interrupted_cmd_id"], action.data["cmd_id"])
        await self.disconnect()
        self.assertTrue(self.socket.sent.empty())


if __name__ == "__main__":
    # Emit real in-memory server frames for TurnSettlementTests in Swift.
    class Trace(TurnSettlement):
        async def read(self, expected):
            event = await super().read(expected)
            if expected != "session.created":
                print(event.to_json())
            return event

    result = Trace("test_signed_undo_after_settlement").run()
    if not result.wasSuccessful():
        raise RuntimeError(result.errors + result.failures)
