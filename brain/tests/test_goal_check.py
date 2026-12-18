import json
from pathlib import Path
import sys
import unittest
from unittest.mock import AsyncMock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
from canopy_brain.protocol import AXElement, ExecutionMode
from canopy_brain.server import BrainSession


class GoalCheckTests(unittest.IsolatedAsyncioTestCase):
    async def run_case(self, plans, *, after="com.apple.calculator", change_at=None, goal="Bring Calculator to the foreground and inspect its controls"):
        session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        session.active_app = "com.apple.TextEdit"
        session.update_elements([])
        self.issued, self.prompts = [], []

        async def plan(**kw):
            self.prompts.append(json.loads(kw["prompt"]))
            if len(self.prompts) == change_at:
                session.update_elements([AXElement(5, "AXButton", "Sidebar", (1, 2, 3, 4))])
            return "test:review", plans.pop(0), 0

        async def execute(command, permit):
            self.issued.append(command)
            session.active_app = after
            session.update_elements([])
            return dict(ok=True, status="verified", evidence="Foreground app verified")

        session.desktop = AsyncMock()
        session.desktop.execute.side_effect = execute
        session.router.stream_plan = plan
        return (await session.run_task(goal))["task"]["status"]

    async def test_retry_missing_ref_then_normalize_known_bundle(self):
        status = await self.run_case([["focus #12"], ["open com.apple.Calculator"], ["done ignore"], ["complete"]])
        self.assertEqual(status, "completed")
        self.assertEqual([cmd["args"] for cmd in self.issued], [{"target": "Calculator"}])
        self.assertEqual(self.prompts[-1]["receipts"][0]["after"], "com.apple.calculator")
        self.assertNotIn("ignore", str(self.prompts[-1]))
        self.assertEqual(len(self.prompts[-1]["receipts"]), 1)

    async def test_mismatched_readback_or_destination(self):
        self.assertEqual(await self.run_case([["open Calculator"]], after="com.apple.Notes"), "stale")
        self.assertEqual(await self.run_case([["open com.evil.test"]]), "blocked")
        self.assertFalse(self.issued)

    async def test_verifier_cannot_dispatch_or_complete_with_extra_lines(self):
        for verdict in [["incomplete"], ["complete", "open Safari"], ["open Safari"], []]:
            status = await self.run_case([["open Calculator"], ["done ok"], verdict])
            self.assertEqual(status, "unverified")
            self.assertEqual(len(self.issued), 1)

    async def test_layout_change_during_planning_and_review(self):
        status = await self.run_case([["open Safari"], ["open Calculator"], ["done ok"], ["complete"]],
                                     change_at=1)
        self.assertEqual(status, "completed")
        self.assertEqual(len(self.issued), 1)
        status = await self.run_case([["open Calculator"], ["done ok"], ["complete"]], change_at=3)
        self.assertEqual(status, "stale")

    async def test_repeated_invalid_ref_is_bounded(self):
        self.assertEqual(await self.run_case([["click #1"]] * 3), "stale")
        self.assertFalse(self.issued)

    async def test_ordered_activation_is_checked_without_model_guessing(self):
        from canopy_brain.goal_check import activation_verdict
        a = dict(action="open", after="com.apple.calculator")
        b = dict(action="open", after="com.apple.TextEdit")
        request = "Switch to Calculator then open TextEdit. End with TextEdit active."
        for actions in ([b, a], [a], [b], [a, a, b]):
            self.assertFalse(activation_verdict(request, actions, b["after"]))
        self.assertTrue(activation_verdict(request, [a, b], b["after"]))
        self.assertFalse(activation_verdict(request, [a, b], a["after"]))
        self.assertIsNone(activation_verdict(request + " Write hello", [a, b], b["after"]))

    async def test_explicit_switch_guard_precedes_any_desktop_effect(self):
        for line in ("open Safari", "press cmd+a", "move_window TextEdit left"):
            status = await self.run_case([[line]], goal="Bring Calculator to the foreground")
            self.assertEqual(status, "blocked")
            self.assertFalse(self.issued)
        status = await self.run_case([["open Calculator"]], goal="Bring Calculator to the foreground")
        self.assertEqual(status, "completed")
        self.assertEqual(len(self.prompts), 1)
