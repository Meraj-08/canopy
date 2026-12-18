"""Delayed synthetic native writes over the authenticated in-memory bridge."""
import asyncio
from unittest.mock import AsyncMock

if __package__:
    from .test_voice_session import VoiceSessionFixture, SPEECH
else:
    from test_voice_session import VoiceSessionFixture, SPEECH

from canopy_brain.protocol import Envelope, make_owner_proof
from canopy_brain.safety import DispatchPermit, PermitIssuer


class InterruptedActions(VoiceSessionFixture):
    options = {"mode": "drive", "drive_consent": True, "capabilities": ["task.started", "voice.observe"]}
    app = "com.apple.TextEdit"

    async def asyncSetUp(self):
        await super().asyncSetUp()
        self.native = PermitIssuer(secret=b"test-owner")
        self.release = asyncio.Event()
        self.serial = asyncio.Lock()
        self.effects = []

    async def accept(self, started=False):
        if not started:
            await self.read("task.started")
        event = await self.read("action.execute")
        action = event.data
        permit = DispatchPermit(**action["permit"])
        self.assertEqual((event.session, permit.session_id, permit.cmd_id, permit.target_app),
                         (self.sid, self.sid, action["cmd_id"], self.app))
        self.assertEqual(self.native.consume(permit), (True, None))
        self.assertEqual(self.native.action_proof(action, permit), action["action_proof"])
        self.assertEqual(action["kind"], "scroll")

        async def apply():
            async with self.serial:
                await self.release.wait()
                self.effects.append(permit.cmd_id)
                self.submit("ax.elements", active_app=self.app, elements=[], cmd_id=permit.cmd_id)
                self.submit("action.result", cmd_id=permit.cmd_id, ok=True, verified=True, evidence="AX moved")

        return asyncio.create_task(apply())

    async def begin(self):
        self.submit("ax.elements", active_app=self.app, elements=[{"ref": 1, "role": "AXButton"}])
        self.submit("input.text.append", text="scroll down")
        return await self.accept()

    def assert_retired(self, task, status="stopped"):
        self.assertEqual(task["status"], status)
        self.assertEqual(task.get("interrupted_cmd_id"), "0001")
        self.assertIn("may have changed", task["summary"])
        self.assertTrue(self.session.stopped)
        self.assertIsNone(self.session.active_app)
        self.assertFalse(self.session.elements)
        self.assertIsNone(self.session.latest_frame_jpeg)
        self.assertIsNone(self.session.desktop.pending)
        self.assertFalse(self.session.undo_stack)
        self.assertEqual(next(iter(self.session.tasks.values())).commands_dispatched, 1)

    async def reject_late_result(self, first):
        self.release.set()
        await first
        for code in ("unexpected_observation", "unexpected_result"):
            self.assertEqual((await self.read("error")).data["code"], code)
        self.assertEqual(self.effects, ["0001"])
        self.assertFalse(self.session.elements)
        self.assertTrue(self.socket.sent.empty())

    async def test_stop_then_repeat_while_native_is_delayed(self):
        first = await self.begin()
        self.submit("live.stop")
        stopped = (await self.read("task.updated")).data["task"]
        await self.read("live.state")
        self.submit("ax.elements", active_app=self.app, elements=[])
        self.submit("input.text.append", text="scroll down")
        event = await asyncio.wait_for(self.socket.sent.get(), 1)
        second = await self.accept(started=True) if event.type == "task.started" else None
        self.release.set()
        await first
        if second:
            await second
        self.assertEqual(self.effects, ["0001"], stopped)
        self.assert_retired(stopped)
        self.assertEqual(event.data["code"], "unexpected_observation")
        for code in ("inactive", "unexpected_observation", "unexpected_result"):
            self.assertEqual((await self.read("error")).data["code"], code)
        self.submit("undo.request")
        self.submit("live.start")
        self.submit("input.text.append", text="scroll down")
        for _ in range(3):
            self.assertEqual((await self.read("error")).data["code"], "inactive")

    async def test_correction_after_dispatch_does_not_start_replacement_speech(self):
        await self.listen()
        first = await self.begin()
        self.feed(1, SPEECH)
        self.assert_retired((await self.read("task.updated")).data["task"])
        self.feed(2, bytes(26 * 960))
        await self.reject_late_result(first)
        self.stt.transcribe.assert_not_called()

    async def test_timeout_then_late_success_cannot_resume(self):
        self.session.desktop.timeout = .08
        first = await self.begin()
        self.assert_retired((await self.read("task.updated")).data["task"], "timeout")
        await self.read("budget.update")
        await self.reject_late_result(first)
        self.submit("input.text.append", text="scroll down")
        self.assertEqual((await self.read("error")).data["code"], "inactive")

    async def test_dismiss_while_transport_send_is_suspended(self):
        async def sent_but_blocked(wire):
            await self.socket.send(wire)
            await asyncio.Event().wait()

        self.session.desktop.send = sent_but_blocked
        first = await self.begin()
        self.submit("task.dismiss")
        self.assert_retired((await self.read("task.updated")).data["task"])
        await self.reject_late_result(first)

    async def test_terminal_receipt_failure_retires_before_next_request(self):
        failed = asyncio.Event()
        send = self.socket.send

        async def fail_receipt(wire):
            if Envelope.from_json(wire).type == "task.updated":
                failed.set()
                raise OSError("terminal receipt lost")
            await send(wire)

        self.socket.close = AsyncMock()
        self.socket.send = fail_receipt
        first = await self.begin()
        self.release.set()
        await first
        await asyncio.wait_for(failed.wait(), 1)
        self.socket.send = send
        self.submit("input.text.append", text="scroll down")
        self.assertEqual((await self.read("error")).data["code"], "inactive")
        self.socket.close.assert_awaited_once()
        self.assertEqual(self.session.interrupted_cmd_id, "0001")
        self.assertTrue(self.session.stopped)
        self.assertIsNone(self.session.active_app)
        self.assertEqual(self.effects, ["0001"])

    async def test_transport_failure_after_delivery(self):
        async def sent_then_failed(wire):
            await self.socket.send(wire)
            raise OSError("synthetic transport failure")

        self.session.desktop.send = sent_then_failed
        first = await self.begin()
        self.assert_retired((await self.read("task.updated")).data["task"], "failed")
        await self.read("budget.update")
        await self.reject_late_result(first)

    async def test_planner_catches_transport_error_but_cannot_hide_lost_result(self):
        async def plan(**kwargs):
            return "test:planner", ["scroll 640 400 0 -420"], 1

        async def interrupted_send(wire):
            await self.socket.send(wire)
            raise RuntimeError("synthetic lost reply")

        self.session.router.stream_plan = plan
        self.session.desktop.send = interrupted_send
        self.submit("ax.elements", active_app=self.app, elements=[])
        self.submit("input.text.append", text="Find the travel itinerary in the document")
        first = await self.accept()
        self.assert_retired((await self.read("task.updated")).data["task"], "failed")
        await self.read("budget.update")
        await self.reject_late_result(first)

    async def test_interrupted_between_verified_mutation_and_replanning(self):
        planning = asyncio.Event()

        async def plan(**kwargs):
            if not planning.is_set() and not self.effects:
                return "test:planner", ["scroll 640 400 0 -420"], 1
            planning.set()
            await asyncio.Event().wait()

        self.session.router.stream_plan = plan
        self.submit("ax.elements", active_app=self.app, elements=[])
        self.submit("input.text.append", text="Find the travel itinerary in the document")
        first = await self.accept()
        self.release.set()
        await first
        await asyncio.wait_for(planning.wait(), 1)
        self.submit("live.stop")
        self.assert_retired((await self.read("task.updated")).data["task"])
        await self.read("live.state")
        self.assertEqual(self.effects, ["0001"])
        self.assertEqual(next(iter(self.session.tasks.values())).commands_verified, 1)

    async def test_cancel_after_result_queued_before_worker_consumes_it(self):
        first = await self.begin()
        # No yield between the packets. Socket reader resolves the Future but
        # processes the stop before the waiting worker can commit the receipt.
        self.submit("ax.elements", active_app=self.app, elements=[], cmd_id="0001")
        self.submit("action.result", cmd_id="0001", ok=True, verified=True, evidence="AX moved")
        self.submit("live.stop")
        self.assert_retired((await self.read("task.updated")).data["task"])
        await self.read("live.state")
        await self.reject_late_result(first)

    async def test_read_only_interruption_does_not_retire_session(self):
        async def plan(**kwargs):
            return "test:planner", ['inspect "TextEdit"'], 1

        self.session.router.stream_plan = plan
        self.submit("ax.elements", active_app=self.app, elements=[])
        self.submit("input.text.append", text="Find the travel itinerary in the document")
        await self.read("task.started")
        self.assertEqual((await self.read("action.execute")).data["kind"], "inspect")
        self.submit("live.stop")
        task = (await self.read("task.updated")).data["task"]
        self.assertNotIn("interrupted_cmd_id", task)
        self.assertFalse(self.session.stopped)
        await self.read("live.state")
        first = await self.begin()
        self.release.set()
        await first
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")
        await self.read("budget.update")

    async def test_completed_turn_is_not_charged_to_next_cancellation(self):
        first = await self.begin()
        self.release.set()
        await first
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")
        await self.read("budget.update")
        await self.listen()
        self.feed(1)
        await self.read("ax.query")
        self.submit("live.stop")
        task = (await self.read("task.updated")).data["task"]
        self.assertNotIn("interrupted_cmd_id", task)
        self.assertFalse(self.session.stopped)
        await self.read("live.state")

    async def test_new_session_needs_new_target_and_rejects_old_results(self):
        first = await self.begin()
        self.submit("task.dismiss")
        self.assert_retired((await self.read("task.updated")).data["task"])
        await self.reject_late_result(first)
        old = self.sid
        await self.disconnect()
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        nonce = "test-reconnect"
        self.socket.inbox.put_nowait(Envelope("session.create", {
            **self.options, "target_app": self.app, "owner_nonce": nonce,
            "owner_proof": make_owner_proof("test-owner", nonce),
        }).to_json())
        self.sid = (await self.read("session.created")).session
        self.assertNotEqual(self.sid, old)
        self.submit("input.text.append", text="scroll down")
        await self.read("task.started")
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["commands_dispatched"], 0)
        await self.read("budget.update")
        self.release.clear()
        second = await self.begin()
        for kind in ("ax.elements", "action.result"):
            self.socket.inbox.put_nowait(Envelope(kind, {"cmd_id": "0001"}, session=old).to_json())
            self.assertEqual((await self.read("error")).data["code"], "no_session")
        self.assertEqual(self.effects, ["0001"])
        self.release.set()
        await second
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual((task["status"], task["commands_verified"]), ("completed", 1))
        await self.read("budget.update")


class InterruptedLegacyUndo(VoiceSessionFixture):
    async def test_lost_undo_receipt_never_reopens_history(self):
        for position in ("left", "right"):
            self.submit("input.text.append", text="move TextEdit " + position)
            move = (await self.read("action.execute")).data
            self.submit("action.result", cmd_id=move["cmd_id"], ok=True, verified=True,
                        evidence="AX position and size matched")
            await self.read("task.updated")
            await self.read("budget.update")
        self.assertEqual(len(self.session.undo_stack), 2)
        self.submit("undo.request")
        undo = (await self.read("action.execute")).data
        send = self.socket.send

        async def delivered_then_failed(wire):
            await send(wire)
            if Envelope.from_json(wire).type == "undo.result":
                raise OSError("delivery uncertain")

        self.socket.send = delivered_then_failed
        self.socket.close = AsyncMock(side_effect=OSError("already closed"))
        self.submit("action.result", cmd_id=undo["cmd_id"], ok=True, verified=True, evidence="Restored")
        await self.read("undo.result")
        self.submit("undo.request")
        self.assertEqual((await self.read("error")).data["code"], "inactive")
        self.socket.close.assert_awaited_once()
        self.assertEqual(self.session.interrupted_cmd_id, undo["cmd_id"])
        self.assertFalse(self.session.undo_stack)
        self.assertTrue(self.socket.sent.empty())
