"""In-memory desktop, deterministic planner and local approval replies only."""
import json
import unittest
from unittest.mock import AsyncMock, patch

from canopy_brain.goal_check import unique_search
from canopy_brain.recovery import describe
from canopy_brain.protocol import AXElement, Envelope, ExecutionMode
from canopy_brain.routines import Routine, RoutineStep
from canopy_brain.server import BrainSession

if __package__:
    from .test_edit_review import ReviewFixture
else:
    from test_edit_review import ReviewFixture


APP = "com.apple.TextEdit"


def field(ref=1, label="Draft", focused=True):
    return AXElement(ref, "AXTextField", label, (0, 0, 80, 20), focused=focused)


class ContinuityTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.s = BrainSession(mode=ExecutionMode.BACKGROUND, target_app=APP)
        self.s.update_elements([field()])
        self.s.desktop = AsyncMock()
        self.actions = []
        self.window = "window"
        self.swap_window = False
        self.tokens = ["opaque", "opaque", "opaque", "opaque"]
        self.current = [field()]
        self.additional = []
        self.approvals = []
        self.s.desktop.execute.side_effect = self.execute
        self.s.desktop.send.side_effect = self.approve

    def plan(self, *lines):
        self.s.router.stream_plan = AsyncMock(side_effect=[("test:planner", [line], 1) for line in lines])

    async def approve(self, wire):
        request = Envelope.from_json(wire).data
        self.approvals.append(request["editor_ref"])
        fields = [el.safe_summary() for el in self.current + self.additional]
        self.s.review.resolve(Envelope("confirm.reply", dict(review_id=request["review_id"],
            approved=True, target_app=APP, elements=fields), session=self.s.session_id))

    async def execute(self, command, permit):
        self.assertTrue(command["action_proof"])
        self.assertEqual(permit["target_app"], APP)
        self.actions.append(command["kind"])
        if command["kind"] == "verify" and self.swap_window:
            self.window = "replaced"
        self.s.update_elements(self.current)
        token = self.tokens.pop(0)
        return dict(ok=True, status="verified", evidence="Matched", edit_effect="append",
                    _editors={APP: token} if token else {},
                    _windows={APP: [self.window, "visible", "display 1", "left"]})

    async def test_missing_instant_evidence(self):
        for goal in ("type hello", "select all", "press shift+left"):
            with self.subTest(goal=goal):
                self.tokens = [None]
                task = (await self.s.run_task(goal))["task"]
                self.assertEqual(task["status"], "unverified")
                self.assertEqual(task["commands_verified"], 0)

    async def test_changed_after_direct_dictation(self):
        self.tokens = ["original", "changed"]
        task = (await self.s.run_task("type hello"))["task"]
        self.assertEqual(task["status"], "unverified")
        self.assertEqual(self.actions, ["type", "inspect"])
        self.assertFalse(self.approvals)

    async def test_direct_literal_one_write_and_private_readback(self):
        outcome = await self.s.run_task("type hello")
        self.assertEqual(outcome["task"]["status"], "completed")
        self.assertEqual(self.actions, ["type", "inspect"])
        self.assertFalse(self.approvals)
        self.assertNotIn("opaque", str(outcome))

    async def test_focus_changed_on_read_only_refresh(self):
        self.plan("inspect TextEdit", "type yes", "done ok", "complete")
        self.current = [field(2)]
        task = (await self.s.run_task('Append "yes"'))["task"]
        self.assertEqual(task["status"], "stale")
        self.assertEqual(self.actions, ["inspect"])
        self.assertFalse(self.approvals)

    async def test_requested_focus_may_change_target(self):
        self.s.update_elements([field(), field(2, focused=False)])
        self.current = [field(2)]
        self.plan("focus #2", "type yes", "done ok", "complete")
        task = (await self.s.run_task('Focus the field and append "yes"'))["task"]
        self.assertEqual(task["status"], "completed")
        self.assertEqual(self.approvals, [2])

    def test_search_alias_classification_matches_native_and_prompt(self):
        goal = 'Fill the search field with "yes"'
        for label in ("ſearch", "SEARCH ﬁeld", "\x1cSearch Box\xa0", " ſearch ﬁeld "):
            with self.subTest(label=label):
                self.s.update_elements([field(2, label)])
                self.assertTrue(unique_search(self.s.elements, 2))
                prompt = json.loads(describe(self.s, [], goal))
                self.assertEqual(prompt["controls"][0]["label"], "search")
                self.s.update_elements([field(label="Search"), field(2, label, False)])
                self.assertFalse(unique_search(self.s.elements, 1))
        for label in ("Ｓearch", "Search  box", "Search Results", "Search\u200b"):
            self.assertFalse(unique_search({1: field(label=label)}, 1))

    async def test_casefold_alias_added_at_approval(self):
        self.current = [field(label="Search")]
        self.s.update_elements(self.current)
        self.additional = [field(2, "ſearch ﬁeld", False)]
        self.plan("ax_set #1 yes", "done ok", "complete")
        task = (await self.s.run_task('Fill the search field with "yes"'))["task"]
        self.assertEqual(task["status"], "stale")
        self.assertEqual(self.approvals, [1])
        self.assertFalse(self.actions)

    async def test_approval_adds_second_search_alias(self):
        self.current = [field(label="Search")]
        self.s.update_elements(self.current)
        self.additional = [field(2, "Search box", False)]
        self.plan("ax_set #1 yes", "done ok", "complete")
        task = (await self.s.run_task('Fill the search box with "yes"'))["task"]
        self.assertEqual(task["status"], "stale")
        self.assertEqual(self.approvals, [1])
        self.assertFalse(self.actions)

    async def test_background_placement_uses_scoped_validation(self):
        self.plan("move_window TextEdit left", "done ok", "complete")
        task = (await self.s.run_task("Could you put TextEdit on the left half of the screen?"))["task"]
        self.assertEqual(task["status"], "completed")
        self.assertEqual(self.actions, ["move_window", "verify"])
        self.assertEqual(self.s.desktop.execute.await_args.args[0]["args"], {"expect": "scoped_window"})

    async def test_routine_cannot_override_goal(self):
        for goal in ("Inspect TextEdit", 'Append "yes"', "Open Pages and create a blank document",
                     "Fill the search box", 'Inspect TextEdit then append "yes"', "Inspect Notes and export it"):
            self.actions.clear()
            self.tokens = ["opaque"]
            with self.subTest(goal=goal):
                self.s.routines.register(Routine(goal, APP, "", [RoutineStep("focus", "AXTextField", "Draft")]))
                self.plan("say stop")
                task = (await self.s.run_task(goal))["task"]
                self.assertEqual(task["status"], "blocked")
                self.assertFalse(self.actions)

    async def test_background_wrong_window_cannot_complete(self):
        self.swap_window = True
        self.plan("move_window TextEdit left", "done ok", "complete")
        task = (await self.s.run_task("Could you put TextEdit on the left half of the screen?"))["task"]
        self.assertEqual(task["status"], "unverified")

    async def test_named_search_can_target_unfocused_field(self):
        self.current = [field(), field(2, "Search", False)]
        self.s.update_elements(self.current)
        self.plan("ax_set #2 yes", "done ok", "complete")
        task = (await self.s.run_task('Fill the search box with "yes"'))["task"]
        self.assertEqual(task["status"], "completed")
        self.assertEqual(self.approvals, [2])

    async def test_generic_fill_cannot_choose_another_field(self):
        self.current = [field(), field(2, "Title", False)]
        self.s.update_elements(self.current)
        self.plan("ax_set #2 yes", "done ok", "complete")
        task = (await self.s.run_task('Fill the field with "yes"'))["task"]
        self.assertEqual(task["status"], "stale")
        self.assertFalse(self.approvals)
        self.assertFalse(self.actions)

    async def run_saved_write(self, *tail):
        steps = [RoutineStep("type", "AXTextField", "Draft", "yes"), *tail]
        self.s.routines.register(Routine("Morning setup", APP, "", steps))
        result = await self.s.run_task("Morning setup")
        self.assertEqual(result["route"], "routine")
        self.assertEqual(self.approvals, [1])
        return result["task"]["status"]

    async def test_routine_missing_editor_proof(self):
        self.tokens = [None]
        self.assertEqual(await self.run_saved_write(), "unverified")
        self.assertEqual(self.actions, ["ax_set"])

    async def test_routine_changed_after_reviewed_write(self):
        self.tokens = ["before", "different"]
        self.assertEqual(await self.run_saved_write(), "unverified")
        self.assertEqual(self.actions, ["ax_set", "inspect"])

    async def test_routine_lost_effect_on_later_step(self):
        self.tokens = ["before", None, "before"]
        self.assertEqual(await self.run_saved_write(RoutineStep("verify", text=APP)), "unverified")
        self.assertEqual(self.actions, ["ax_set", "verify"])

    async def test_routine_retains_proof_through_last_step(self):
        self.assertEqual(await self.run_saved_write(RoutineStep("verify", text=APP)), "completed")
        self.assertEqual(self.actions, ["ax_set", "verify", "inspect"])

    async def test_implicit_editor_switch_during_wait(self):
        self.plan("wait 50", "type yes", "done ok", "complete")
        self.current = [field(2)]
        with patch("canopy_brain.recovery.asyncio.sleep", new=AsyncMock()):
            task = (await self.s.run_task('Append "yes"'))["task"]
        self.assertEqual(task["status"], "stale")
        self.assertFalse(self.approvals)
        self.assertEqual(self.actions, ["inspect"])

    async def test_wait_cannot_hide_lost_selection(self):
        self.plan("press cmd+a", "wait 50", "type yes", "done ok", "complete")
        self.tokens = ["before", None, "before", "before"]
        with patch("canopy_brain.recovery.asyncio.sleep", new=AsyncMock()):
            task = (await self.s.run_task('Select all text then replace the selection with "yes"'))["task"]
        self.assertEqual(task["status"], "unverified")
        self.assertFalse(self.approvals)
        self.assertEqual(self.actions, ["press", "inspect"])

    async def test_restored_ref_after_wait_cannot_reauthorize_an_implicit_edit(self):
        self.plan("wait 50", "inspect TextEdit", "type yes", "done ok", "complete")
        with patch("canopy_brain.recovery.asyncio.sleep", side_effect=lambda _: self.s.update_elements([field(2)])):
            task = (await self.s.run_task('Append "yes"'))["task"]
        self.assertEqual(task["status"], "stale")
        self.assertFalse(self.approvals)
        self.assertEqual(self.actions, ["inspect"])

    async def test_wait_preserves_an_intact_selection(self):
        self.plan("press cmd+a", "wait 50", "type yes", "done ok", "complete")

        async def replace(command, permit):
            result = await self.execute(command, permit)
            if command["kind"] == "type":
                self.assertEqual(command["args"]["expect"], "replace_selection")
                result["edit_effect"] = "replace_selection"
            return result

        self.s.desktop.execute.side_effect = replace
        with patch("canopy_brain.recovery.asyncio.sleep", new=AsyncMock()):
            task = (await self.s.run_task('Select all text then replace the selection with "yes"'))["task"]
        self.assertEqual(task["status"], "completed")
        self.assertEqual(self.approvals, [1])
        self.assertEqual(self.actions, ["press", "inspect", "type", "inspect"])

    async def test_distinct_routine_name_remains_available(self):
        self.s.routines.register(Routine("Morning setup", APP, "", [RoutineStep("focus", "AXTextField", "Draft")]))
        result = await self.s.run_task("Morning setup")
        self.assertEqual(result["route"], "routine")
        self.assertEqual(self.actions, ["focus"])


class InstantProtocolTests(ReviewFixture):
    options = dict(mode="drive", drive_consent=True, capabilities=["task.started"])

    async def test_saved_write_requires_review_and_independent_correlated_inspection(self):
        self.session.routines.register(Routine("Morning setup", APP, "",
            [RoutineStep("type", "AXTextArea", "Draft", "hello")]))
        self.session.router.stream_plan = AsyncMock()
        self.post("input.text.append", text="Morning setup")
        await self.read("task.started")
        request = (await self.read("confirm.request")).data
        self.assertIsNone(self.session.desktop.pending)
        self.approve(request["review_id"])
        for kind, token in (("ax_set", "editor-A"), ("inspect", "editor-B")):
            action = (await self.read("action.execute")).data
            self.assertEqual(action["kind"], kind)
            self.assertTrue(action["action_proof"])
            self.assertEqual(action["permit"]["target_app"], APP)
            self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=action["cmd_id"])
            self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                      evidence="Matched", editors={APP: token})
        await self.status("unverified")
        self.session.router.stream_plan.assert_not_awaited()

    async def literal(self):
        self.session.router.stream_plan = AsyncMock()
        self.post("input.text.append", text='type "hello then open Calculator"')
        await self.read("task.started")
        first = (await self.read("action.execute")).data
        self.assertEqual(first["kind"], "type")
        self.assertEqual(first["args"]["text"], "hello then open Calculator")
        self.assertTrue(first["action_proof"])
        self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=first["cmd_id"])
        self.post("action.result", cmd_id=first["cmd_id"], ok=True, verified=True,
                  evidence="Matched", editors={APP: "private-token"})
        check = (await self.read("action.execute")).data
        self.assertNotEqual(first["cmd_id"], check["cmd_id"])
        self.assertEqual(check["kind"], "inspect")
        self.assertTrue(check["action_proof"])
        self.assertEqual(check["permit"]["target_app"], APP)
        self.session.router.stream_plan.assert_not_awaited()
        return check["cmd_id"]

    async def test_tracked_success(self):
        check = await self.literal()
        self.post("ax.elements", active_app=APP, elements=[self.field], cmd_id=check)
        self.post("action.result", cmd_id=check, ok=True, verified=True,
                  evidence="Matched", editors={APP: "private-token"})
        outcome = (await self.read("task.updated")).data
        self.assertEqual(outcome["task"]["status"], "completed")
        self.assertNotIn("private-token", str(outcome))

    async def test_no_final_snapshot(self):
        check = await self.literal()
        self.post("action.result", cmd_id=check, ok=True, verified=True,
                  evidence="Matched", editors={APP: "private-token"})
        await self.status("unverified")

    async def test_stop_during_instant_inspection(self):
        await self.literal()
        self.post("task.dismiss")
        await self.status("stopped")
        self.assertIsNone(self.session.desktop.pending)
