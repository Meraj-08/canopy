"""Paused ordinary Drive tasks, with synthetic planner replies and native effects."""
import asyncio
import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

from canopy_brain.app_notes import AppNotesRouter
from canopy_brain.audio import route
from canopy_brain.multilingual import split_wake_prefix
from canopy_brain.protocol import Envelope, make_owner_proof
from canopy_brain.providers import parse_provider_spec
from canopy_brain.safety import DispatchPermit, PermitIssuer
from canopy_brain.storage.checkpoints import CheckpointStore
from test_live_window_plan import WindowFixture
from test_voice_session import Socket, SPEECH
from test_voice_route import request

RIGHT = "move_window TextEdit right"
CHANGE = "Actually, move TextEdit right"


class TestWindowCorrection(WindowFixture):
    options = dict(WindowFixture.options, confirmations=True, revoked_tasks=[],
                   capabilities=[*WindowFixture.options["capabilities"], "task.progress", "voice.route.v1"])
    pause_before_edit = True

    async def listen(self):
        # PairedOpenFixture has installed the scripted local transcriber.
        route.prepare.return_value.items.extend(["Canopy, " + CHANGE, "Canopy, resume"])
        self.submit("live.start", **request(), live_corrections=True)
        await self.read("live.state")

    async def park(self, spoken=False):
        correction = CHANGE
        await self.begin(spoken)
        progress = (await self.read("task.progress")).data
        self.assertEqual([s["done"] for s in progress["steps"]], [True, False])
        self.assertEqual(progress["steps"][1]["placement"], dict(app="TextEdit", window=22, redirected=False))
        await asyncio.wait_for(self.waiting.wait(), 2)
        if spoken:
            self.feed(3, SPEECH)
        else:
            self.submit("task.pause")
        await self.read("task.pausing")
        self.assertEqual((await self.read("task.paused")).data,
                         dict(resume_id=progress["id"], uncertain=False))
        if spoken:
            self.feed(4, bytes(26 * 960))
            transcript = (await self.read("live.correction")).data["text"]
            correction, addressed = split_wake_prefix(transcript)
            self.assertTrue(addressed)
            self.feed(5)
            self.assertEqual((await self.read("live.correction")).data["text"], "Canopy, resume")
        self.submit("confirm.reply", review_id="retired", approved=True)
        return progress["id"], correction

    async def reconnect(self, token, reply):
        await self.disconnect()
        self.assertTrue(self.socket.sent.empty())
        self.socket = Socket()
        self.handler = asyncio.create_task(self.server.handle_connection(self.socket))
        nonce = "window-resume-" + token
        self.socket.inbox.put_nowait(Envelope("session.create", dict(
            self.options, owner_nonce=nonce, owner_proof=make_owner_proof("test-owner", nonce))).to_json())
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]
        self.session.router = AppNotesRouter([parse_provider_spec("ollama:fixture")], budget=self.session.budget)
        self.session.router.stream_plan = AsyncMock(side_effect=reply if callable(reply) else [
            ("ollama:fixture", [reply], 1), ("ollama:fixture", ['done "Placed"'], 1)])
        self.observation("ax.elements", self.opened)

    async def unconfirmed(self, token, correction):
        # An ordinary Resume cannot authorize the correction or spend the
        # checkpoint. Only the separate Continue is confirmed.
        self.submit("task.resume", text="resume", resume_id=token, correction=correction, confirmed=False)
        await self.read("task.started")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")
        await self.read("budget.update")
        self.session.router.stream_plan.assert_not_awaited()

    async def resume_move(self, reply, spoken=False, *, correction=None, refused=False, token=None,
                          stale_scan=False):
        if token is None:
            token, staged = await self.park(spoken)
            if correction is None:
                correction = staged
        await self.reconnect(token, reply)
        if correction:
            await self.unconfirmed(token, correction)
        self.submit("task.resume", text="resume", resume_id=token,
                    correction=correction, confirmed=bool(correction))
        await self.read("task.started")
        if refused:
            self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")
            self.session.router.stream_plan.assert_not_awaited()
            return
        inspect = (await self.read("action.execute")).data
        self.assertEqual(inspect["kind"], "inspect")
        self.observation("ax.elements", self.rescanned, cmd_id=inspect["cmd_id"])
        self.submit("action.result", cmd_id=inspect["cmd_id"], ok=True, verified=True, evidence="Inspected")
        self.assertNotIn(token, self.server.paused)
        if stale_scan:
            self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")
            self.session.router.stream_plan.assert_not_awaited()
            return
        revised = (await self.read("task.progress")).data
        self.assertNotEqual(token, revised["id"])
        self.assertEqual(revised["steps"][1]["placement"]["redirected"], bool(correction))
        expected = correction.split(", ")[1] if correction else "move TextEdit left"
        self.assertEqual([(s["request"], s["done"]) for s in revised["steps"]],
                         [("open TextEdit", True), (expected, False)])
        return revised["id"]

    async def test_superseded_side(self):
        await self.resume_move("move_window TextEdit left")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")

    async def check_right(self, spoken, reply):
        await self.resume_move(reply, spoken)
        move = (await self.read("action.execute")).data
        self.assertEqual(move["kind"], "move_window")
        self.assertEqual(move["args"], {"app": "TextEdit", "position": "right"})
        verifier = PermitIssuer(secret=b"test-owner")
        permit = move["permit"]
        self.assertEqual(move["action_proof"], verifier.action_proof(move, DispatchPermit(**permit)))
        self.assertEqual((permit["session_id"], permit["window_id"], permit["capture_generation"]),
                         (self.sid, 22, 3))
        self.edited(move["cmd_id"])
        self.submit("action.result", cmd_id=move["cmd_id"], ok=True, verified=True,
                    evidence="AX position and size matched")
        self.assertTrue(all(s["done"] for s in (await self.read("task.progress")).data["steps"]))
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")

    async def test_typed(self):
        await self.check_right(False, RIGHT)

    @unittest.skipUnless(importlib.util.find_spec("cryptography"), "install checkpoints extra")
    async def test_encrypted_pause(self):
        db = Path(self.enterContext(tempfile.TemporaryDirectory())) / "pause.db"
        self.server.checkpoints = CheckpointStore(db, "test-owner")
        await self.check_right(False, RIGHT)

    async def test_spoken(self):
        await self.check_right(True, 'plan 1 [[],[["window","move TextEdit right",[]]]] :: ' + RIGHT)

    async def test_retired_node(self):
        await self.resume_move("node 2 :: " + RIGHT)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")

    async def test_replayed_open(self):
        await self.resume_move("open TextEdit")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")

    async def test_other_app(self):
        await self.resume_move("move_window Finder right")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")

    async def test_added_display(self):
        await self.resume_move(RIGHT + " on display 2")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")

    async def test_ambiguous_correction(self):
        await self.resume_move(RIGHT, correction=CHANGE + " or left", refused=True)

    async def test_changed_application(self):
        await self.resume_move(RIGHT, correction="Actually, move Finder right", refused=True)

    async def test_changed_window(self):
        self.rescanned = dict(self.rescanned, window_id=23)
        await self.resume_move(RIGHT, stale_scan=True)

    async def test_ambiguous_window(self):
        self.rescanned = dict(self.rescanned, scan_status="ambiguous")
        await self.resume_move(RIGHT, stale_scan=True)

    async def test_denied_move_does_not_retry(self):
        await self.resume_move(RIGHT)
        move = (await self.read("action.execute")).data
        self.assertEqual(move["args"]["position"], "right")
        self.submit("action.result", cmd_id=move["cmd_id"], ok=False, verified=False,
                    dispatch_certainty="not_sent", reason="You did not approve this step.")
        self.assertNotEqual((await self.read("task.updated")).data["task"]["status"], "completed")
        self.session.router.stream_plan.assert_awaited_once()

    async def test_uncertain_move_has_no_checkpoint(self):
        await self.resume_move(RIGHT)
        move = (await self.read("action.execute")).data
        self.submit("task.pause")
        await self.read("task.pausing")
        self.assertEqual((await self.read("task.paused")).data, dict(resume_id=None, uncertain=True))
        self.submit("action.result", cmd_id=move["cmd_id"], ok=False, verified=False,
                    dispatch_certainty="not_sent")

        self.submit("task.dismiss")
        await self.read("task.updated")
        self.assertFalse(self.server.paused)

    async def interrupt_reply(self, event):
        entered, late = asyncio.Event(), asyncio.Event()

        async def delayed(**kwargs):
            entered.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                late.set()
                return "ollama:fixture", [RIGHT], 1

        token = await self.resume_move(delayed)
        await asyncio.wait_for(entered.wait(), 1)
        self.submit(event)
        await asyncio.wait_for(late.wait(), 1)
        return token

    async def test_stop_discards_late_reply(self):
        await self.interrupt_reply("task.dismiss")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stopped")
        self.assertFalse(self.server.paused)

    async def test_second_correction_retires_right(self):
        token = await self.interrupt_reply("task.pause")
        await self.read("task.pausing")
        self.assertEqual((await self.read("task.paused")).data, dict(resume_id=token, uncertain=False))
        await self.resume_move(RIGHT, token=token, correction="Actually, move TextEdit center")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "blocked")

    async def test_original_resume_needs_no_new_confirmation(self):
        await self.resume_move("move_window TextEdit left", correction="")
        move = (await self.read("action.execute")).data
        self.assertEqual(move["args"], {"app": "TextEdit", "position": "left"})
        self.edited(move["cmd_id"])
        self.submit("action.result", cmd_id=move["cmd_id"], ok=True, verified=True,
                    evidence="AX position and size matched")
        await self.read("task.progress")
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "completed")

    async def test_cancel_before_continue(self):
        token, correction = await self.park()
        await self.reconnect(token, RIGHT)
        await self.unconfirmed(token, correction)
        self.assertIn(token, self.server.paused)
        self.submit("task.dismiss", resume_id=token)
        await self.read("task.updated")
        self.assertNotIn(token, self.server.paused)
        self.session.router.stream_plan.assert_not_awaited()

    async def test_scope_drift_during_plan(self):
        async def drift(**kwargs):
            self.session.scope_id = "22222222-2222-2222-2222-222222222222"
            return "ollama:fixture", [RIGHT], 1

        await self.resume_move(drift)
        self.assertEqual((await self.read("task.updated")).data["task"]["status"], "stale")
