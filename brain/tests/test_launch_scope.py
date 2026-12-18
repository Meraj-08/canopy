import sys
import unittest
from pathlib import Path
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.protocol import ExecutionMode
from canopy_brain.server import BrainSession


class LaunchScopeTests(unittest.IsolatedAsyncioTestCase):
    async def run_goal(self, text, *observations):
        s = self.session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        s.desktop = AsyncMock()
        s.active_app = "com.apple.finder"
        s.update_elements([])
        targets = iter(observations)
        self.calls = []

        async def execute(command, permit):
            self.calls.append((command["kind"], permit["target_app"]))
            observed = next(targets)
            if observed:
                s.active_app = observed
                s.update_elements([])
            return dict(ok=True, status="verified", evidence="Native action matched")

        s.desktop.execute.side_effect = execute
        response = await s.run_task(text)
        self.assertEqual(response["route"], "instant")
        return response["task"]

    async def test_wrong_app_on_first_switch_prevents_followup(self):
        for observed in ["com.apple.Safari", "com.apple.finder", None]:
            task = await self.run_goal("open Calculator फिर टेक्स्ट एडिट खोलो", observed)
            self.assertEqual(task["status"], "stale")
            self.assertEqual(task["commands_verified"], 0)
            self.assertIsNone(self.session.last_app)
            self.assertEqual(len(self.calls), 1)

    async def test_final_switch_cannot_poison_followup_context(self):
        task = await self.run_goal("open Calculator फिर टेक्स्ट एडिट खोलो",
                                   "com.apple.calculator", "com.apple.Notes")
        self.assertEqual(task["status"], "stale")
        self.assertEqual(task["commands_verified"], 1)
        self.assertEqual(self.session.last_app, "Calculator")

    async def test_every_verified_launch_rebinds_the_next_permit(self):
        task = await self.run_goal("open Calculator फिर टेक्स्ट एडिट खोलो",
                                   "com.apple.calculator", "com.apple.TextEdit")
        self.assertEqual(task["status"], "completed")
        self.assertEqual(self.calls, [("open", "com.apple.finder"), ("open", "com.apple.calculator")])
        self.assertEqual(self.session.last_app, "TextEdit")

    async def test_final_non_launch_rejects_app_switch(self):
        task = await self.run_goal("scroll down", "com.apple.Safari")
        self.assertEqual(task["status"], "stale")
        self.assertEqual(task["commands_verified"], 0)
