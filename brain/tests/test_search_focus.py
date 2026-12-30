"""Scripted Drive planner through signed dispatch. No browser or model."""
from dataclasses import replace
from uuid import uuid4

if __package__:
    from .test_general_act import GeneralActFixture, button, refused, sent, verified
else:
    from test_general_act import GeneralActFixture, button, refused, sent, verified

from canopy_brain.recovery import _search_field


class SearchFocusTests(GeneralActFixture):
    goal = 'Focus "Search" then type "Ada"'

    def setUp(self):
        super().setUp()
        self.s.active_app = "com.apple.Safari"
        self.s.scan_status = "complete"
        self.s.scope_id = str(uuid4())
        self.field = button(1, "Search", "AXTextField")
        self.focused = button(2, "Search", "AXTextField", focused=True)
        self.s.update_elements([self.field], window_id=41)

    async def attempt(self, proposal):
        await self.run_goal(
            [proposal, 'type "Ada"', 'done "finished"', "complete"],
            [(verified("AX focus matched"), [self.focused], self.s.active_app, 41),
             (refused(), [self.focused], self.s.active_app, 41)], self.goal)
        self.assertEqual([c["kind"] for c in self.commands], ["focus", "type"])
        self.assertNotIn("review", self.commands[0]["args"])
        self.assertEqual(self.commands[0]["element"], 1)
        self.assertEqual(self.commands[1]["args"]["text"], "Ada")
        self.assertNotEqual(self.permits[0]["permit_id"], self.permits[1]["permit_id"])

    async def test_explicit_focus(self):
        await self.attempt("focus #1")

    async def test_press_proposed_for_focus(self):
        await self.run_goal(["ax_press #1"], [(refused(), [self.field])], self.goal)
        self.assertEqual([c["kind"] for c in self.commands], ["focus"])

    async def test_reobserved_focus_before_denied_edit(self):
        await self.attempt("ax_press #1")

    async def test_verified_edit_completes_both_steps(self):
        task = await self.run_goal(
            ["ax_press #1", 'type "Ada"', 'done "finished"', "complete"],
            [(verified("AX focus matched"), [self.focused], self.s.active_app, 41),
             (verified("AX selection replacement matched"), [self.focused], self.s.active_app, 41)], self.goal)
        self.assertEqual(task["status"], "completed", task)
        self.assertEqual([c["kind"] for c in self.commands], ["focus", "type"])
        self.assertEqual(self.prompts[1]["verified_goal_steps_1_based"], [1])

    async def test_moved_field_stops_before_type(self):
        moved = replace(self.focused, frame=(12, 2, 3, 4))
        task = await self.run_goal(["ax_press #1"], [
            (verified("AX focus matched"), [moved], self.s.active_app, 41)], self.goal)
        self.assertEqual(task["status"], "unverified")
        self.assertEqual([c["kind"] for c in self.commands], ["focus"])

    async def test_explicit_press_is_not_focus(self):
        await self.run_goal(["ax_press #1"], [(refused(), [self.field])], 'Press "Search" then type "Ada"')
        self.assertEqual([c["kind"] for c in self.commands], ["ax_press"])

    async def test_repeat_request_keeps_press(self):
        await self.run_goal(["ax_press #1"], [(refused(), [self.field])], self.goal + ' then focus "Search"')
        self.assertEqual([c["kind"] for c in self.commands], ["ax_press"])

    async def test_only_unique_safe_candidate(self):
        self.assertEqual(_search_field(self.s), self.field)
        for change in (dict(role="AXLink"), dict(role="AXButton"), dict(label="Submit"),
                       dict(frame=()), dict(frame=(1, 2, float("nan"), 4)),
                       dict(ambiguous=True), dict(secure=True), dict(enabled=False), dict(label="Password")):
            self.s.update_elements([replace(self.field, **change)], window_id=41)
            self.assertIsNone(_search_field(self.s), change)
        self.s.update_elements([self.field, button(2, "search")], window_id=41)
        self.assertIsNone(_search_field(self.s))
        self.s.update_elements([self.field], window_id=41)
        self.s.scope_id = None
        self.assertIsNone(_search_field(self.s))
        self.s.scope_id = str(uuid4())
        self.s.scan_status = "truncated"
        self.assertIsNone(_search_field(self.s))

    async def test_private_window_never_dispatches(self):
        self.s.update_elements([self.field, button(2, "", "CanopyPrivateWindow")], window_id=41)
        await self.run_goal(["ax_press #1"], [], self.goal)
        self.assertEqual(self.commands, [])

    async def test_unverified_focus_does_not_retry_or_type(self):
        task = await self.run_goal(["ax_press #1"], [
            (sent(), [self.focused], self.s.active_app, 41)], self.goal)
        self.assertEqual(task["status"], "unverified")
        self.assertEqual([c["kind"] for c in self.commands], ["focus"])

    async def test_streamed_proposal_uses_focus_before_signing(self):
        async def stream(**kwargs):
            yield "local:fixture", "ax_press #1", 1.0

        self.s.router.stream_plan_lines = stream
        await self.run_goal([], [(refused(), [self.field])], self.goal)
        self.assertEqual([c["kind"] for c in self.commands], ["focus"])
        self.assertNotIn("review", self.commands[0]["args"])

    async def test_different_ref_keeps_original_press(self):
        fields = [self.field, button(3, "Submit")]
        self.s.update_elements(fields, window_id=41)
        await self.run_goal(["ax_press #3"], [(refused(), fields)], self.goal)
        self.assertEqual([(c["kind"], c["element"]) for c in self.commands], [("ax_press", 3)])

    async def test_stop_after_focus_prevents_type(self):
        self.stop_after_focus = True
        task = await self.run_goal(["ax_press #1"], [
            (verified("AX focus matched"), [self.focused], self.s.active_app, 41)], self.goal)
        self.assertEqual(task["status"], "stopped")
        self.assertEqual([c["kind"] for c in self.commands], ["focus"])

    async def native(self, raw):
        await super().native(raw)
        if getattr(self, "stop_after_focus", False):
            self.s.stop_all()
