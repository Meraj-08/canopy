"""Adversarial local plans: no native desktop or provider."""
import unittest
from unittest.mock import AsyncMock

from canopy_brain.goal_check import allows_textedit_creation, receipt, verify_goal
from canopy_brain.commands import parse_command
from canopy_brain.instant import match_instant_command
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.server import BrainSession

APP = "com.apple.TextEdit"
NOTES = "com.apple.Notes"


class ScopeTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.s = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        self.s.active_app = APP
        self.s.update_elements([AXElement(1, "AXTextArea", "Draft", (1, 2, 3, 4), focused=True),
                                AXElement(2, "AXSlider", "Zoom", (1, 2, 3, 4))])
        self.s.desktop = AsyncMock()
        self.s.desktop.execute.return_value = dict(ok=False, status="failed")

    async def test_before_any_permit_or_review(self):
        for goal, line in [
            ("Inspect TextEdit", "open Safari"),
            ("Inspect TextEdit", "focus #1"),
            ("Set zoom to 75%", "drag #2 25"),
            ("Select all text in TextEdit", "press right"),
            ("Move TextEdit left and inspect TextEdit", "move_window TextEdit right"),
            ("Open Pages and create a blank document", "new_document"),
            ('Append "yes"', "type no"),
            ('Append "yes" in Notes', "type yes"),
        ]:
            with self.subTest(goal=goal, line=line):
                self.s.router.stream_plan = AsyncMock(return_value=("test:planner", [line], 1))
                self.s.review_timeout = 0.01
                self.s.desktop.reset_mock()
                task = (await self.s.run_task(goal))["task"]
                self.s.desktop.execute.assert_not_awaited()
                self.s.desktop.send.assert_not_awaited()
                self.assertEqual(task["commands_dispatched"], 0)

    async def test_ambiguous_never_falls_through(self):
        self.s.router.stream_plan = AsyncMock(return_value=("test:planner", ["say stop"], 1))
        for goal in ("Please type hello and open Notes", "Could you type hello in Notes?",
                     "type hello inside Pages", "type hello using Word", "Type hello & open Notes",
                     "type hello for Notes", "type\nopen Calculator", "Please likho hello phir open Notes"):
            with self.subTest(goal=goal):
                self.s.router.stream_plan.reset_mock()
                self.s.desktop.reset_mock()
                task = (await self.s.run_task(goal))["task"]
                self.s.router.stream_plan.assert_not_awaited()
                self.s.desktop.execute.assert_not_awaited()
                self.assertEqual(task["status"], "handoff")

    def test_literals_and_unknown_documents(self):
        for goal, value in [('Please type "hello and open Notes"', "hello and open Notes"),
                            ("type hello!", "hello!"), ("type don't panic", "don't panic"),
                            ("लिखो नमस्ते।", "नमस्ते।")]:
            with self.subTest(goal=goal):
                self.assertEqual(match_instant_command(goal).commands[0].args["text"], value)
        for app in ("Pages", "Word", "Terminal", "Notes Pro", "TextEdit Plus"):
            with self.subTest(app=app):
                self.assertFalse(allows_textedit_creation(f"Open {app} and create a blank document"))

    async def test_identity_drift_and_missing_final_effect(self):
        goal = 'Select all text and replace the selection with "yes"'
        rows = [receipt(parse_command(line), APP, APP, "ok", goal, effect="replace_selection")
                for line in ("press cmd+a", "type yes")]
        self.s.router.stream_plan = AsyncMock(return_value=("test:review", ["complete"], 1))
        for first, second in [({}, {}), ({APP: "a"}, {APP: "b"}), ({APP: "a"}, {})]:
            with self.subTest(first=first, second=second):
                rows[0]["_editors"], rows[1]["_editors"] = first, second
                self.assertEqual(await verify_goal(self.s, goal, rows, {}), (False, 0))
        self.s.router.stream_plan.assert_not_awaited()
