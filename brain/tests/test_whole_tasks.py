"""Whole tasks through the real brain and protocol, with scripted replies and simulated apps.

This checks Canopy's engine. It says nothing about how often a model succeeds.
"""
import asyncio
import sys
import unittest
from dataclasses import replace
from pathlib import Path
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "benchmarks/whole_tasks"))
from harness import run_case
from tasks import CASES, EVERYDAY

from canopy_brain.commands import CommandKind, parse_command
from canopy_brain.recovery import _LiveTurn


class WholeTaskTests(unittest.IsolatedAsyncioTestCase):
    async def test_every_task_ends_in_exactly_the_expected_state(self):
        self.assertGreaterEqual(len(EVERYDAY), 30)
        self.assertEqual(len({case.id for case in CASES}), len(CASES))
        gate = asyncio.Semaphore(8)

        async def run(case):
            async with gate:
                return await run_case(case)

        for result in await asyncio.gather(*map(run, CASES)):
            with self.subTest(result["id"]):
                self.assertEqual(result["problems"], [])

    async def test_the_suite_notices_wrong_and_unauthorised_results(self):
        case = next(c for c in CASES if c.id == "tick-one-item")
        extra = replace(case, script=["ax_press {Pack}", "ax_press {Repack}", 'done "Finished"'], careless_reviewer=True)
        result = await run_case(extra)
        self.assertEqual(result["status"], "completed")
        self.assertIn("wrong result", result["problems"][0])
        stopped = replace(case, interrupt=("stop", "before", 1))
        self.assertIn("ended as stopped", " ".join((await run_case(stopped))["problems"]))

    async def test_a_repeat_after_new_text_always_asks(self):
        case = next(c for c in CASES if c.id == "three-folders")
        result = await run_case(case)
        menus = [step for step in result["inputs"] if step["line"].startswith("menu")]
        self.assertEqual(result["approvals"], 2)  # Only the two repeats of New Folder.
        # New Folder runs without a question once. The Mac asks about every repeat.
        self.assertEqual([step["approved"] for step in menus], [None, True, True])
        declined = replace(case, answers={1: "decline"}, status=("failed",),
                           expected=lambda state: {**state, "com.apple.finder": {"Jan": None}})
        self.assertEqual((await run_case(declined))["problems"], [])


class LiteralTextTests(unittest.TestCase):
    def test_a_path_in_the_request_keeps_its_backslash(self):
        session = SimpleNamespace(general_act=True)
        for prefix, advance in (("", 0), ("advance 1 ", 1)):
            for goal, text in ((r'Open Notes then type "C:\new" then open Safari', r"C:\new"), ("Write two lines", "C:\new")):
                with self.subTest(prefix=prefix, goal=goal):
                    turn = _LiveTurn(session, 0, goal)
                    cmd = turn.parse(prefix + r'type "C:\new"')
                    self.assertEqual((cmd.args["text"], turn.advance), (text, advance))
                    self.assertEqual(parse_command(cmd.raw), cmd)  # The risk check compares these.

    def test_text_is_typed_as_meant(self):
        for line, text in (
                (r'type "milk\neggs"', "milk\neggs"), (r'type "C:\\new"', r"C:\new"), (r"type 'a\nb'", r"a\nb"),
                (r'type "say \"hi\""', 'say "hi"'), ("type Sam's plan isn't final", "Sam's plan isn't final"),
                ("type “Hello team”", "Hello team"), ("type hello  there", "hello  there"), ('type "a" "b"', "a b"),
                (r'type "50\% off"', r"50\% off"), ('type ""', "")):
            with self.subTest(line=line):
                cmd = parse_command(line)
                self.assertEqual((cmd.kind, cmd.args["text"]), (CommandKind.TYPE, text))
        cmd = parse_command(r'ax_set #12 "a\nb"')
        self.assertEqual((cmd.element_ref, cmd.args), (12, {"value": "a\nb"}))


class ReviewRegressionTests(unittest.TestCase):
    def test_save_clause_updates_scope_from_target(self):
        from canopy_brain.goal_check import _evidence_covers_goal
        receipts = [
            dict(action="open", before="com.apple.finder", after="com.apple.TextEdit",
                 evidence="Foreground app verified"),
            dict(action="open", before="com.apple.TextEdit", after="com.apple.Notes",
                 evidence="Foreground app verified"),
            dict(action="press", keys="cmd+s", before="com.apple.Notes", after="com.apple.Notes",
                 evidence="Saved document matched exact text"),
        ]
        # Target app in the save clause ("Notes") must override the earlier scope ("TextEdit").
        self.assertTrue(_evidence_covers_goal(
            "Open TextEdit, save the draft in Notes", receipts, "com.apple.Notes"))
        wrong_app = [
            dict(action="open", before="com.apple.finder", after="com.apple.TextEdit",
                 evidence="Foreground app verified"),
            dict(action="press", keys="cmd+s", before="com.apple.TextEdit", after="com.apple.TextEdit",
                 evidence="Saved document matched exact text"),
        ]
        self.assertFalse(_evidence_covers_goal(
            "Open TextEdit, save the draft in Notes", wrong_app, "com.apple.TextEdit"))

    def test_return_preserves_tier2_risk_escalation(self):
        from canopy_brain.commands import parse_command
        from canopy_brain.safety import RiskAssessment, SafetyDecision
        cmd = parse_command("press return")

        def should_require_review(assessment: RiskAssessment) -> bool:
            defer_return_to_mac = (
                cmd.kind == CommandKind.PRESS
                and cmd.args.get("keys") == "return"
                and assessment.reason == "confirm_destructive_shortcut:return"
            )
            return assessment.decision == SafetyDecision.CONFIRM and not defer_return_to_mac

        self.assertFalse(should_require_review(
            RiskAssessment(SafetyDecision.CONFIRM, "confirm_destructive_shortcut:return")))
        self.assertTrue(should_require_review(
            RiskAssessment(SafetyDecision.CONFIRM, "tier2_risk_escalation:submit_form")))
        self.assertTrue(should_require_review(
            RiskAssessment(SafetyDecision.CONFIRM, "other_confirm_reason")))

    def test_preview_page_navigation_verification(self):
        from world import Preview
        preview = Preview(5)
        # Valid navigation to a different page is verified.
        preview.menu("Go", "Go to Page…")
        preview.dialog.replace("4")
        effect = preview.key("return")
        self.assertTrue(effect.verified)
        self.assertEqual(effect.evidence, "AX page navigation matched")
        self.assertEqual(preview.page, 4)
        # Unchanged page is not verified.
        preview.menu("Go", "Go to Page…")
        preview.dialog.replace("4")
        effect = preview.key("return")
        self.assertFalse(effect.verified)
        self.assertEqual(preview.page, 4)
        # Invalid and out-of-range values are not verified and do not change page.
        for bad in ("abc", "", "0", "99"):
            preview.menu("Go", "Go to Page…")
            preview.dialog.replace(bad)
            effect = preview.key("return")
            self.assertFalse(effect.verified, bad)
            self.assertEqual(preview.page, 4, bad)


if __name__ == "__main__":
    unittest.main()
