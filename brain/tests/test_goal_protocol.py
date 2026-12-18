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
        if expected == "blocked":
            await self.status(expected)
            self.assertEqual(self.session.router.stream_plan.await_count, 1)
            return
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
        await self.card(hashlib.sha256(b"other").hexdigest(), "blocked")

    async def append_result(self, effect, expected, token="opaque-local"):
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
                  evidence="Private title", edit_effect=effect, editors={"com.apple.TextEdit": "opaque-local"})
        self.assertEqual(action["args"]["expect"], "append")
        if effect == "append":
            check = (await self.read("action.execute")).data
            self.assertEqual(check["kind"], "inspect")
            self.assertTrue(check["action_proof"])
            self.post("ax.elements", active_app="com.apple.TextEdit", elements=[self.field], cmd_id=check["cmd_id"])
            self.post("action.result", cmd_id=check["cmd_id"], ok=True, verified=True, evidence="Fresh",
                      editors={"com.apple.TextEdit": token})
        await self.status(expected)
        calls = self.session.router.stream_plan.await_args_list
        self.assertEqual(len(calls), 3 if effect == "append" else 2)
        for private in ("opaque-local", "Private title", "Draft"):
            self.assertNotIn(private, str(calls))

    async def test_changed_after_review(self):
        await self.append_result("append", "unverified", "other-editor")

    async def test_missing_effect_after_review(self):
        await self.append_result("append", "unverified", None)

    async def test_append_from_native_readback(self):
        await self.append_result("append", "completed")

    async def test_evidence_text_cannot_turn_replacement_into_append(self):
        await self.append_result("replace_selection", "unverified")

    async def test_window_facts_bound_to_action_stay_local(self):
        await self.window_check("local-only", "completed")

    async def test_window_changed_during_review(self):
        await self.window_check("different", "unverified")

    async def window_check(self, final_id, expected):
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
        final = (await self.read("action.execute")).data
        self.assertEqual(final["kind"], "verify")
        self.post("ax.elements", active_app=app, elements=[], cmd_id=final["cmd_id"])
        self.post("action.result", cmd_id=final["cmd_id"], ok=True, verified=True,
                  evidence="Verified", windows={app: [final_id, "visible", "display 1", "left"]})
        await self.status(expected)
        self.assertNotIn("local-only", str(self.session.router.stream_plan.await_args_list))

    async def test_polite_literal_keeps_review_and_decline(self):
        self.session.router.stream_plan = AsyncMock()
        self.post("input.text.append", text='Could you please type "hello and open Notes"?')
        await self.read("task.started")
        request = (await self.read("confirm.request")).data
        self.assertEqual(request["command"]["args"]["text"], "hello and open Notes")
        self.approve(request["review_id"], approved=False)
        await self.status("declined")
        self.session.router.stream_plan.assert_not_awaited()

    async def test_select_replace_then_inspect_same_editor(self):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("test:planner", [line], 1) for line in
            ("press cmd+a", "type yes", "inspect TextEdit", "done ok", "complete")
        ])
        self.post("input.text.append", text='Select all text and replace the selection with "yes" then inspect TextEdit')
        await self.read("task.started")
        for kind in ("press", "type", "inspect", "inspect"):
            if kind == "type":
                request = (await self.read("confirm.request")).data
                self.assertEqual(request["command"]["args"]["expect"], "replace_selection")
                self.approve(request["review_id"])
            action = (await self.read("action.execute")).data
            self.assertEqual(action["kind"], kind)
            self.assertTrue(action["action_proof"])
            self.post("ax.elements", active_app="com.apple.TextEdit", elements=[self.field], cmd_id=action["cmd_id"])
            self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="Matched",
                      edit_effect="replace_selection", editors={"com.apple.TextEdit": "private-editor"})
        await self.status("completed")
        self.assertNotIn("private-editor", str(self.session.router.stream_plan.await_args_list))

    async def test_stop_during_final_readback(self):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("test:planner", [line], 1) for line in ("press cmd+a", "done ok", "complete")
        ])
        self.post("input.text.append", text="Select all text in TextEdit")
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.post("ax.elements", active_app="com.apple.TextEdit", elements=[self.field], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="Matched",
                  editors={"com.apple.TextEdit": "local"})
        check = (await self.read("action.execute")).data
        self.assertEqual(check["kind"], "inspect")
        self.post("task.dismiss")
        await self.status("stopped")
        self.assertIsNone(self.session.desktop.pending)

    async def test_missing_selection_identity_stops_before_review(self):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("test:planner", [line], 1) for line in ("press cmd+a", "type yes")
        ])
        self.post("input.text.append", text='Select all text then replace the selection with "yes"')
        await self.read("task.started")
        action = (await self.read("action.execute")).data
        self.post("ax.elements", active_app="com.apple.TextEdit", elements=[self.field], cmd_id=action["cmd_id"])
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="Matched")
        await self.status("unverified")
        self.assertEqual(self.session.router.stream_plan.await_count, 1)

    async def test_two_explicit_appends_each_require_new_review(self):
        self.session.router.stream_plan = AsyncMock(side_effect=[
            ("test:planner", [line], 1) for line in ("type yes", "type yes", "done ok", "complete")
        ])
        self.post("input.text.append", text='Append "yes" then append "yes"')
        await self.read("task.started")
        reviews = set()
        for kind in ("type", "type", "inspect"):
            if kind == "type":
                request = (await self.read("confirm.request")).data
                self.assertNotIn(request["review_id"], reviews)
                reviews.add(request["review_id"])
                self.approve(request["review_id"])
            action = (await self.read("action.execute")).data
            self.assertEqual(action["kind"], kind)
            self.post("ax.elements", active_app="com.apple.TextEdit", elements=[self.field], cmd_id=action["cmd_id"])
            self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True, evidence="Matched",
                      edit_effect="append", editors={"com.apple.TextEdit": "local"})
        await self.status("completed")
