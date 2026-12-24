"""Admission tests with scripted planner proposals and no native input."""
from unittest.mock import AsyncMock

from canopy_brain.instant import match_instant_command, open_conflicts_with_request
from canopy_brain.protocol import ExecutionMode
from canopy_brain.providers import ModelRouter, ProviderSpec

if __package__:
    from .test_routine_scope import LocalPlanFixture, verified
else:
    from test_routine_scope import LocalPlanFixture, verified


class LaunchAdmission(LocalPlanFixture):
    async def test_short_chain_still_checks_each_launch(self):
        self.s.scan_status = "complete"
        self.s.router.stream_plan = AsyncMock()
        self.outcomes = [(verified("Foreground app verified"), [], app)
                         for app in ("com.apple.Notes", "com.apple.iCal")]
        await self.s.run_task("open Notes then Calendar")
        self.assertEqual([c["args"]["target"] for c in self.commands], ["Notes", "Calendar"])
        self.s.router.stream_plan.assert_not_called()
        for goal in ("open Notes then Calendar if ready", "open Notes then Calendar?",
                     "open Notes then Calendar then Safari then Finder then Calculator"):
            self.assertIsNone(match_instant_command(goal))

    async def test_question_is_not_a_local_launch(self):
        for goal in ("open Notes?", "Notes kholo?", "नोट्स खोलो?", "open Zéd?",
                     "open Notes?!", "Notes kholo?!", "नोट्स खोलो?।"):
            self.assertIsNone(match_instant_command(goal))

    async def test_standalone_refusal_needs_no_lookup_or_planner(self):
        for goal in ("Zed mat kholo", "Zed मत खोलो", "नोट्स मत खोलो", "“Notes” mat kholo", "Zed nahin kholo",
                     "Zed na kholo", "Zed नहीं खोलो", "never open Notes", "Please don't open Zed",
                     "dont open Zed", "don’t open Zed", 'do not open "Zed Studio"'):
            with self.subTest(goal=goal):
                self.setUp()
                self.s.router.stream_plan = AsyncMock()
                task = (await self.s.run_task(goal))["task"]
                self.s.router.stream_plan.assert_not_called()
                self.assertFalse(self.commands)
                self.assertEqual(task["status"], "blocked")

    async def test_launch_constraints_in_both_live_modes(self):
        allowed = [
            ("Mail", "open Mail and draft a reply to Sam, don't send it"),
            ("Notes", "open Notes and write that I am not coming"),
            ("Notes", "write a note that I'm not coming today"),
            ("Mail", "reply to Sam but do not send it"),
            ("Notes", "open Notes then press Draft, do not delete anything"),
            ("Mail", "Mail kholo aur reply likho, bhejna mat"),
            ("Notes", "Notes खोलो और लिखो कि मैं नहीं आऊँगा"),
            ("Finder", "find the invoice in Downloads and do not move it"),
            ("Safari", "open Safari, do not use Chrome"),
            ("Safari", "don't open Notes, open Safari"),
            ("Safari", "Go to Safari, find flights, never book anything"),
            ("Notes", "Notes kholo aur likho main nahi aaunga"),
            ("Notes", 'open Notes and write "never open Notes"'),
            ("Notes", "don't open it, open Notes"),
            ("Notes", "write about letters, not Notes"),
            ("Notes", "don't forget to open Notes"), ("Notes", "never mind, open Notes"),
            ("Mail", "open Mail, don't open any attachments"), ("Notes", "open Notes. Do not delete anything."),
        ]
        refused = [
            ("Notes", "don't open Notes, open Safari"), ("Notes", "Notes mat kholo"),
            ("Notes", "नोट्स मत खोलो"), ("Notes", "don't open it"), ("Safari", "open Notes, not Safari"),
            ("Notes", "keep Notes closed while you open Safari and Calendar"),
            ("Notes", "नोट्स बंद ही रहने दो और सफारी फिर Calendar खोलो"),
            ("Notes", "Notes band rehne do aur Safari phir Calendar kholo"),
            ("Notes", "Safari kholo lekin Notes nahi kholna"),
            ("Notes", "do not open Notes, open Notes"), ("Notes", "don't open Notes until I say yes"),
            ("Notes", "Safari kholo, Notes nahin"), ("Notes", "Safari खोलो, नोट्स नहीं"),
            ("Notes", "dont start Notes"), ("Notes", "ise mat kholo"), ("Notes", "never launch Notes"),
        ]
        for name, goal in allowed + refused:
            with self.subTest(goal=goal):
                self.assertEqual(open_conflicts_with_request(goal, name), (name, goal) in refused)

    async def test_negative_open_is_refused_even_when_planner_proposes_it(self):
        for mode in (ExecutionMode.DRIVE, ExecutionMode.BACKGROUND):
            for goal, name in (("open Notes, don't open Zed", "Zed"), ("Notes kholo, Zed mat kholo", "Zed"),
                               ("नोट्स खोलो, Zed मत खोलो", "Zed"), ("don't open it, type Hello", "Notes"),
                               ("do not open anything, type Hello", "Notes"),
                               ("कुछ मत खोलो, लिखो Hello", "Notes"), ("don't open Notes, open Safari", "Notes"),
                               ("do not open Notes, open Notes", "Notes"),
                               ("don't open Notes, open Safari", "com.apple.Notes"),
                               ('do not open "Notes", open Notes', "Notes"),
                               ('the message says "open Notes", do not open it', "Notes")):
                with self.subTest(goal=goal, mode=mode):
                    self.setUp()
                    self.s.mode = mode
                    self.s.router = ModelRouter([ProviderSpec("ollama", "fixture")])
                    self.s.router.stream_plan = AsyncMock(return_value=("local:fixture", [f'open "{name}"'], 0))
                    task = (await self.s.run_task(goal))["task"]
                    self.s.router.stream_plan.assert_awaited_once()
                    self.assertFalse(self.commands)
                    self.assertEqual(task["status"], "blocked")
                    self.assertIn("Which app", task["summary"])
