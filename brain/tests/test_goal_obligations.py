"""Offline routing and completion regressions with a deliberately permissive reviewer."""
import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.commands import parse_command
from canopy_brain.goal_check import allows_textedit_creation, receipt, requests_document, verify_goal
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.server import BrainSession


APP = "com.apple.TextEdit"


class GoalObligations(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        self.session.active_app = APP
        self.controls = {
            1: AXElement(1, "AXTextField", "Search", (1, 2, 3, 4), focused=True),
            2: AXElement(2, "AXSlider", "Zoom", (1, 2, 3, 4)),
        }
        self.session.update_elements(list(self.controls.values()))
        self.session.desktop = AsyncMock()
        self.session.desktop.execute.return_value = dict(ok=True, status="verified", evidence="Matched")
        self.session.router.stream_plan = AsyncMock(return_value=("test:review", ["complete"], 1))

    async def test_ambiguous_dictation_never_dispatches(self):
        for goal in ("Type hello in Notes", 'Type "hello" in Notes', "type hello and open Calculator",
                     "likho hello phir open Notes", "लिखो नमस्ते और नोट्स खोलो", 'type "unfinished',
                     "type hello;open Safari", "type hello into UnknownApp"):
            with self.subTest(goal=goal):
                task = (await self.session.run_task(goal))["task"]
                self.assertEqual(task["status"], "handoff")
                self.assertEqual(task["commands_dispatched"], 0)
        self.session.desktop.execute.assert_not_awaited()
        self.session.router.stream_plan.assert_not_awaited()

    async def test_literal_dictation_is_one_write(self):
        for goal, text in [('type "hello and open Calculator in Notes"', "hello and open Calculator in Notes"),
                           ("likho ‘hello phir open Notes’", "hello phir open Notes"),
                           ("type don't panic", "don't panic")]:
            with self.subTest(goal=goal):
                self.session.desktop.execute.reset_mock()
                result = await self.session.run_task(goal)
                self.assertEqual(result["route"], "instant")
                self.session.desktop.execute.assert_awaited_once()
                action = self.session.desktop.execute.await_args.args[0]
                self.assertEqual((action["kind"], action["args"]["text"]), ("type", text))

    async def test_slider_reset_stops_a_live_plan_before_review(self):
        async def execute(command, permit):
            self.session.update_elements(list(self.controls.values()))
            return dict(ok=True, status="verified", evidence="AX slider Zoom at 75% of range")

        self.session.desktop.execute.side_effect = execute
        self.session.router.stream_plan.side_effect = [
            ("test:planner", [line], 1) for line in ("drag #2 75", "drag #2 25", "done ok", "complete")
        ]
        task = (await self.session.run_task("Set the Zoom slider to 75% of its range"))["task"]
        self.assertEqual(task["commands_verified"], 1)
        self.assertEqual(task["status"], "blocked")
        self.session.desktop.execute.assert_awaited_once()
        self.assertEqual(self.session.router.stream_plan.await_count, 2)

    async def test_overwritten_effects_veto_review(self):
        for goal, commands in [
            ('Fill the search box with "foo"', ["ax_set #1 foo", "ax_set #1 bar"]),
            ("Set zoom to 75%", ["drag #2 75", "drag #2 25"]),
            ("Set zoom to 75% then set zoom to 25%", ["drag #2 75", "drag #2 25"]),
            ('Append "hello"', ["type hello", "press cmd+a", "type goodbye"]),
            ("Select all text", ["press cmd+a", "press right"]),
            ("Select all text", ["press cmd+a", "focus #1"]),
            ('Append "hello"', ["type hello", "inspect TextEdit", "type goodbye"]),
        ]:
            with self.subTest(goal=goal, commands=commands):
                rows = [receipt(parse_command(line), APP, APP, "Matched", goal,
                                controls=self.controls, effect="append") for line in commands]
                self.assertEqual(await verify_goal(self.session, goal, rows, {}), (False, 0))
        self.session.router.stream_plan.assert_not_awaited()

    async def test_requested_updates_and_read_only_tail_still_reach_review(self):
        for goal, commands in [
            ('Fill the search box with "foo"', ["focus #1", "ax_set #1 foo", "inspect TextEdit"]),
            ('Select all text and replace the selection with "hello"', ["press cmd+a", "type hello"]),
        ]:
            with self.subTest(goal=goal):
                rows = [receipt(parse_command(line), APP, APP, "Matched", goal,
                                controls=self.controls, effect="replace_selection") for line in commands]
                self.assertEqual(await verify_goal(self.session, goal, rows, {}), (True, 1))

    def test_document_scope_normalizes_politeness_and_apps(self):
        goal = 'Could you create a blank document and type "Hello"?'
        self.assertTrue(requests_document(goal))
        self.assertTrue(allows_textedit_creation(goal))
        for prefix in ("Bring up Notes", "Would you make Notes active", "नोट्स खोलो", "Inspect Notes"):
            self.assertFalse(allows_textedit_creation(prefix + " and create a blank document"))
        self.assertFalse(allows_textedit_creation("Could you create a new file?"))
        self.assertFalse(allows_textedit_creation("Create a blank document and create a new file"))
        self.assertTrue(allows_textedit_creation("Bring up TextEdit and create a blank document"))
        self.assertFalse(requests_document('Type "create a blank document"'))
