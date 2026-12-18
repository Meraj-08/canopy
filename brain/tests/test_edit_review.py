"""An authenticated desktop must review one exact edit and verify its outcome."""
import asyncio
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import parse_command
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode, make_owner_proof
from canopy_brain.server import CanopyBrainServer

APP = "com.apple.TextEdit"


class TestEditReview(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.incoming = asyncio.Queue()
        self.outgoing = asyncio.Queue()
        self.server = CanopyBrainServer(owner_token="test-token")
        self.handle = asyncio.create_task(self.server.handle_connection(self))
        self.addAsyncCleanup(self.close)
        self.sid = None
        self.post("session.create", owner_nonce="nonce",
                  owner_proof=make_owner_proof("test-token", "nonce"),
                  mode="drive", drive_consent=True)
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
        self.post("ax.elements", active_app=APP, elements=[self.field])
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
