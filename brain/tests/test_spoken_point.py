from unittest.mock import AsyncMock

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src"))
if __package__:
    from . import test_reviewed_gestures as fixtures
else:
    import test_reviewed_gestures as fixtures
from canopy_brain.protocol import AXElement
from canopy_brain.safety import DispatchPermit


class SpokenSubmission(fixtures.ReviewFixture):
    options = dict(fixtures.GestureConnectionTests.options, capabilities=fixtures.GestureConnectionTests.options["capabilities"] + ["act.general.v1", "pointing.v1"])
    observe = fixtures.GestureConnectionTests.observe

    async def submit(self, text, refs, pixels=None, seq=5):
        self.session.router.stream_plan = AsyncMock(side_effect=AssertionError("no fallback"))
        self.observe(active_app="com.apple.finder", elements=[
            AXElement(1, "AXButton", "report.pdf", (130, 100, 90, 40)).safe_summary(),
            AXElement(2, "AXButton", "Archive", (260, 100, 90, 40)).safe_summary()])
        self.post("input.text.append", text=text, pointing=dict(refs=refs, pixels=pixels or [], seq=seq))
        await self.read("task.started")

    async def test_move_signed_in_order(self):
        await self.submit("move this here", [1, 2], [100, 100, 350, 100])
        action = (await self.read("action.execute")).data
        self.assertEqual(action["kind"], "reviewed_drag")
        self.assertEqual(action["args"], dict(x=100, y=100, dx=350, dy=100, target="report.pdf", expect="Archive"))
        permit = DispatchPermit(**action["permit"])
        proof = self.session.permits.action_proof
        self.assertEqual(proof(action, permit), action["action_proof"])
        action["args"]["dx"] = 130
        self.assertNotEqual(proof(action, permit), action["action_proof"])

        self.observe(action["cmd_id"], active_app="com.apple.finder")
        self.post("action.result", cmd_id=action["cmd_id"], ok=True, verified=True,
                  dispatch_certainty="observed_effect", evidence="Moved the reviewed item into the reviewed folder")
        result = (await self.read("task.updated")).data
        self.assertEqual(result["task"]["status"], "completed")
        self.assertNotIn("report.pdf", str(result))

    async def test_wrong_action_is_not_a_command(self):
        await self.submit("don't click that", [2])
        await self.status("blocked")
        self.session.router.stream_plan.assert_not_awaited()

    async def test_click_force_review(self):
        await self.submit("इसको क्लिक करो", [2])
        action = (await self.read("action.execute")).data
        self.assertEqual((action["kind"], action["element"], action["args"]["review"]), ("click", 2, "required"))
        self.post("action.result", cmd_id=action["cmd_id"], ok=False, verified=False, reason="declined")
        self.assertNotEqual((await self.read("task.updated")).data["task"]["status"], "completed")

    async def test_stale_no_planner(self):
        await self.submit("isko click karo", [2], seq=4)
        await self.status("blocked")
        self.session.router.stream_plan.assert_not_awaited()
