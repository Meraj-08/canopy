"""Authenticated in-memory task events. No screen, network, or model."""
import hashlib
from unittest.mock import AsyncMock

if __package__:
    from .test_edit_review import ReviewFixture
else:
    from test_edit_review import ReviewFixture


class GoalProtocolTests(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, capabilities=["task.started"])

    async def card(self, digest, expected):
        order = ["com.apple.calculator", "com.apple.TextEdit"]
        self.session.latest_frame_jpeg = b"original"
        self.session.frame_observation = self.session.observation_id
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("test:synthetic", [line], 1)
            for line in ("open Calculator", "open TextEdit", "done ok", "complete")
        ])
        self.post("input.text.append", card_sha256=digest, card_order=order,
                  text="Read the two app names in the image. Open each once from left to right.")
        await self.read("task.started")
        for app in order:
            action = (await self.read("action.execute")).data
            self.post("ax.elements", active_app=app, elements=[], cmd_id=action["cmd_id"])
            self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                      evidence="Activated", card_order=order)
        await self.status(expected)
        calls = self.session.router.stream_plan.await_args_list
        self.assertEqual(calls[0].kwargs["frame_jpeg"], b"original")
        self.assertNotIn("card_order", str(calls))
        self.assertEqual(len(calls), 4 if expected == "completed" else 3)
        self.assertIsNone(calls[-1].kwargs["frame_jpeg"])
        if expected == "completed":
            self.assertIn("original_card_sequence_matched", calls[-1].kwargs["prompt"])

    async def test_card_order_bound_to_original_frame(self):
        await self.card(hashlib.sha256(b"original").hexdigest(), "completed")

    async def test_wrong_digest_cannot_be_repaired_by_action_metadata(self):
        await self.card(hashlib.sha256(b"other").hexdigest(), "unverified")

    async def append_result(self, effect, expected):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("test:synthetic", [line], 1) for line in ("type hello", "done ok", "complete")
        ])
        self.post("input.text.append", text='Append "hello"')
        await self.read("task.started")
        request = (await self.read("confirm.request")).data
        self.approve(request["review_id"])
        action = (await self.read("action.execute")).data
        self.assertNotIn("edit_effect", action["args"])
        self.post("ax.elements", active_app="com.apple.TextEdit", elements=[self.field], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                  evidence="Append matched", edit_effect=effect)
        await self.status(expected)
        self.assertEqual(self.session.router.stream_plan.await_count, 3 if expected == "completed" else 2)

    async def test_append_from_native_readback(self):
        await self.append_result("append", "completed")

    async def test_evidence_text_cannot_turn_replacement_into_append(self):
        await self.append_result("replace_selection", "unverified")

    async def test_window_facts_bound_to_action_stay_local(self):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("test:synthetic", [line], 1) for line in ("move_window TextEdit left", "done ok", "complete")
        ])
        self.post("input.text.append", text="Could you put TextEdit on the left half of the screen?")
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        app = "com.apple.TextEdit"
        self.post("ax.elements", active_app=app, elements=[], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                  evidence="Verified", windows={app: ["local-only", "visible", "display 1", "left"]})
        await self.status("completed")
        self.assertNotIn("local-only", str(self.session.router.stream_plan.await_args_list))
