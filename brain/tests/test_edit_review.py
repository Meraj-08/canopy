"""An authenticated desktop must review one exact edit and verify its outcome."""
import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.providers import ProviderSpec
from canopy_brain.commands import parse_command
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode, make_owner_proof
from canopy_brain.server import CanopyBrainServer

APP = "com.apple.TextEdit"


class ReviewFixture(unittest.IsolatedAsyncioTestCase):
    owner_token = "test-token"
    server_options = {}

    async def asyncSetUp(self):
        self.incoming = asyncio.Queue()
        self.outgoing = asyncio.Queue()
        self.server = CanopyBrainServer(providers=[ProviderSpec("ollama", "fixture")], owner_token=self.owner_token, **self.server_options)
        self.handle = asyncio.create_task(self.server.handle_connection(self))
        self.addAsyncCleanup(self.close)
        self.sid = None
        self.post("session.create", owner_nonce="nonce",
                  owner_proof=make_owner_proof(self.owner_token, "nonce"),
                  **self.options)
        self.sid = (await self.read("session.created")).session
        self.session = self.server.sessions[self.sid]
        self.field = AXElement(1, "AXTextArea", "Draft", (0, 0, 800, 500), focused=True).safe_summary()
        self.post("ax.elements", active_app=APP, elements=[self.field])

    async def __aiter__(self):
        while (wire := await self.incoming.get()) is not None:
            yield wire

    async def send(self, wire):
        self.outgoing.put_nowait(Envelope.from_json(wire))

    async def close(self):
        self.incoming.put_nowait(None)
        await asyncio.wait_for(self.handle, 1)

    def post(self, msg, **data):
        self.incoming.put_nowait(Envelope(msg, data, session=self.sid).to_json())

    async def read(self, expected):
        event = await asyncio.wait_for(self.outgoing.get(), 1)
        self.assertEqual(event.type, expected, event.data)
        return event

    async def request(self):
        self.post("input.text.append", text="type send email")
        data = (await self.read("confirm.request")).data
        self.assertEqual(self.session.tasks[data["task_id"]].status, "waiting_confirm")
        self.assertNotIn("permit", data["command"])
        self.assertIsNone(self.session.desktop.pending)
        return data["review_id"]

    def approve(self, identifier, **overrides):
        data = dict(approved=True, review_id=identifier, target_app=APP, elements=[self.field])
        self.post("confirm.reply", **{**data, **overrides})

    async def status(self, expected):
        task = (await self.read("task.updated")).data["task"]
        self.assertEqual(task["status"], expected, task)
        self.assertIsNone(self.session.review)


class TestTrackedBackgroundReview(ReviewFixture):
    options = dict(mode="background", target_app=APP, capabilities=["task.started"])

    async def test_stop_at_second_gate_cannot_replay_verified_edit(self):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ["ax_set #1 hello"], 1),
            ("local:fixture", ["ax_set #1 goodbye"], 1),
        ])
        self.post("input.text.append", text="Fill and change the draft")
        await self.read("task.started")
        first = (await self.read("confirm.request")).data
        self.approve(first["review_id"])
        action = (await self.read("action.execute")).data
        self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="AX value matched")
        second = (await self.read("confirm.request")).data
        self.assertEqual(second["task_id"], first["task_id"])
        self.post("task.dismiss")
        await self.status("stopped")
        for request in (first, second):
            self.approve(request["review_id"])
            self.assertEqual((await self.read("error")).data["code"], "unexpected_review")
        self.post("input.text.append", text="Fill and change the draft")
        self.assertEqual((await self.read("error")).data["code"], "inactive")
        task = self.session.tasks[first["task_id"]]
        self.assertEqual((task.status, task.commands_dispatched, task.commands_verified), ("stopped", 1, 1))

    async def test_stop_at_second_gate_cannot_replay_across_sessions_or_modes(self):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ["ax_set #1 hello"], 1),
            ("local:fixture", ["ax_set #1 goodbye"], 1),
        ])
        self.post("input.text.append", text="Fill and change the draft")
        await self.read("task.started")
        first = (await self.read("confirm.request")).data
        self.approve(first["review_id"])
        action = (await self.read("action.execute")).data
        self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="AX value matched")
        second = (await self.read("confirm.request")).data
        self.post("task.dismiss")
        await self.status("stopped")

        # Open a separate Drive session on the same server and verify review IDs
        # and verified edits from the stopped Background session cannot cross over.
        drive_in = asyncio.Queue()
        drive_out = asyncio.Queue()

        class Peer:
            def __aiter__(self_peer):
                return self_peer

            async def __anext__(self_peer):
                wire = await drive_in.get()
                if wire is None:
                    raise StopAsyncIteration
                return wire

            async def send(self_peer, wire):
                drive_out.put_nowait(Envelope.from_json(wire))

        peer = Peer()
        peer_task = asyncio.create_task(self.server.handle_connection(peer))

        async def close_peer():
            drive_in.put_nowait(None)
            await asyncio.wait_for(peer_task, 1)

        self.addAsyncCleanup(close_peer)
        drive_in.put_nowait(Envelope("session.create", dict(
            owner_nonce="nonce-drive",
            owner_proof=make_owner_proof("test-token", "nonce-drive"),
            mode="drive", drive_consent=True,
        )).to_json())
        drive_sid = (await asyncio.wait_for(drive_out.get(), 1)).session
        self.assertNotEqual(drive_sid, self.sid)
        drive_session = self.server.sessions[drive_sid]
        drive_in.put_nowait(Envelope("ax.elements", dict(active_app=APP, elements=[self.field]), session=drive_sid).to_json())
        drive_session.router.stream_plan = AsyncMock(return_value=("local:fixture", ["ax_set #1 new-draft"], 1))
        drive_in.put_nowait(Envelope("input.text.append", dict(text="Fill the draft"), session=drive_sid).to_json())
        drive_req = (await asyncio.wait_for(drive_out.get(), 1)).data
        self.assertNotIn(drive_req["review_id"], (first["review_id"], second["review_id"]))

        # Neither stopped Background review ID can approve the Drive edit.
        for stale_id in (first["review_id"], second["review_id"]):
            drive_in.put_nowait(Envelope("confirm.reply", dict(
                review_id=stale_id, approved=True, target_app=APP, elements=[self.field]
            ), session=drive_sid).to_json())
            err = await asyncio.wait_for(drive_out.get(), 1)
            self.assertEqual(err.type, "error")
            self.assertEqual(err.data["code"], "unexpected_review")
        self.assertIsNone(drive_session.desktop.pending)

        # Cross-session approval using Drive's review ID on the stopped Background session also fails.
        self.approve(drive_req["review_id"])
        self.assertEqual((await self.read("error")).data["code"], "unexpected_review")
        # Drive session remains blocked until its own explicit approval arrives.
        drive_in.put_nowait(Envelope("confirm.reply", dict(
            review_id=drive_req["review_id"], approved=False, target_app=APP, elements=[self.field]
        ), session=drive_sid).to_json())
        declined = await asyncio.wait_for(drive_out.get(), 1)
        self.assertEqual(declined.type, "task.updated")
        self.assertEqual(declined.data["task"]["status"], "declined")
        bg_task = self.session.tasks[first["task_id"]]
        self.assertEqual((bg_task.status, bg_task.commands_dispatched, bg_task.commands_verified), ("stopped", 1, 1))

    async def test_pause_approve_resume_requires_correlated_readback(self):
        for fresh in (True, False):
            self.post("input.text.append", text="type send email")
            started = await self.read("task.started")
            self.assertEqual(started.data, {"mode": "background", "target_app": APP})
            request = (await self.read("confirm.request")).data
            task = self.session.tasks[request["task_id"]]
            self.assertEqual(task.status, "waiting_confirm")
            self.assertIsNone(self.session.desktop.pending)
            self.post("input.text.append", text="type another draft")
            self.assertEqual((await self.read("error")).data["code"], "busy")
            self.approve(request["review_id"])
            action = (await self.read("action.execute")).data
            self.assertEqual(task.status, "running")
            self.assertIsNone(self.session.review)
            self.assertEqual(action["permit"]["target_app"], APP)
            for key, value in request["command"].items():
                self.assertEqual(action[key], value)
            if fresh:
                self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"])
            self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                      evidence="AX selection replacement matched")
            await self.status("completed" if fresh else "unverified")
            self.assertEqual(task.commands_dispatched, 1)
            self.assertEqual(task.commands_verified, int(fresh))
            await self.read("budget.update")

        # After a result without its correlated AX observation, an independent
        # request cannot obtain another review or dispatch a conflicting write.
        self.post("input.text.append", text="type corrected draft")
        await self.read("task.started")
        await self.status("handoff")
        await self.read("budget.update")
        self.assertIsNone(self.session.review)
        self.assertIsNone(self.session.desktop.pending)


class TestEditReview(ReviewFixture):
    options = dict(mode="drive", drive_consent=True)

    async def test_approval_is_one_shot_and_requires_independent_evidence(self):
        key = await self.request()
        self.approve("wrong")
        await self.read("error")
        self.approve(key, command={"kind": "ax_press"})
        action = (await self.read("action.execute")).data
        self.assertEqual(action["args"]["text"], "send email")
        self.assertEqual(action["cmd_id"], "review-" + key)
        self.assertEqual(action["permit"]["target_app"], APP)
        self.approve(key)
        await self.read("error")
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=False)
        await self.status("unverified")

    async def test_rejection_and_non_boolean_confirmation_fail_closed(self):
        for approved in (False, 1, "yes"):
            self.approve(await self.request(), approved=approved)
            await self.status("declined")
            await self.read("budget.update")

    async def test_approval_session_and_each_subsequent_edit_are_independent(self):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ["ax_set #1 hello"], 1),
            ("local:fixture", ["ax_set #1 goodbye"], 1),
        ])
        self.post("input.text.append", text="Fill and change the draft")
        key = (await self.read("confirm.request")).data["review_id"]
        self.incoming.put_nowait(Envelope("confirm.reply", dict(
            review_id=key, approved=True, target_app=APP, elements=[self.field])).to_json())
        await self.read("error")
        self.approve(key)
        action = (await self.read("action.execute")).data
        self.post("ax.elements", cmd_id=action["cmd_id"], active_app=APP, elements=[self.field])
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="AX value matched")
        second = (await self.read("confirm.request")).data
        self.assertNotEqual(second["review_id"], key)
        self.approve(key)
        await self.read("error")
        self.approve(second["review_id"], approved=False)
        await self.status("declined")

    async def test_stale_or_missing_snapshot_cannot_authorize(self):
        for changed in [dict(target_app="com.apple.Safari"), dict(elements=[]),
                        dict(elements=[dict(self.field, focused=False)]),
                        dict(elements=[self.field, dict(self.field, ref=2)]),
                        dict(elements=[dict(self.field, secure=True)]),
                        dict(elements=[dict(self.field, label="Another document")]),
                        dict(elements=[self.field, dict(self.field, ref=2, label="CAPTCHA")])]:
            self.approve(await self.request(), **changed)
            await self.status("stale")
            await self.read("budget.update")

    async def test_replacing_observation_invalidates_request_even_before_reply(self):
        key = await self.request()
        self.post("ax.elements", active_app=APP, elements=[self.field])
        await self.status("stale")
        await self.read("budget.update")
        self.approve(key)
        await self.read("error")

    async def test_expiry_will_never_resume_after_late_approval(self):
        self.session.review_timeout = 0.035
        key = await self.request()
        await self.status("expired")
        await self.read("budget.update")
        self.approve(key)
        await self.read("error")

    async def test_cancel_pending_prompt(self):
        key = await self.request()
        self.post("task.dismiss")
        await self.status("stopped")
        self.approve(key)
        await self.read("error")

    async def test_disabling_prompts_cannot_turn_them_into_permissions(self):
        self.session.review_enabled = False
        self.post("input.text.append", text="type send email")
        await self.status("confirm_required")

    async def test_unsupported_risky_controls_do_not_issue_permits(self):
        self.session.update_elements([AXElement(1, "AXButton", "Delete", (1, 2, 3, 4))])
        for line in ["ax_press #1", "press cmd+q", "ax_set #1 private"]:
            result = await self.session.process_command(parse_command(line))
            self.assertFalse(result["ok"])
        self.assertTrue(self.outgoing.empty())

    async def test_planner_write_requires_fresh_observation_after_approval(self):
        self.session.router.stream_plan = AsyncMock(return_value=("local:fixture", ["ax_set #1 hello"], 1))
        self.post("input.text.append", text="Fill the draft")
        request = (await self.read("confirm.request")).data
        self.approve(request["review_id"])
        action = (await self.read("action.execute")).data
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="AX readback matched")
        await self.status("unverified")
