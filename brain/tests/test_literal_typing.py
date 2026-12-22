"""Authenticated, in-memory literal input. No planner, real desktop or paid calls."""
from unittest.mock import AsyncMock

if __package__:
    from .test_edit_review import ReviewFixture
else:
    from test_edit_review import ReviewFixture


class LiteralBackgroundTests(ReviewFixture):
    options = dict(mode="background", confirmations=True, target_app="com.apple.TextEdit",
                   capabilities=["task.started", "capture.invalidation", "act.general.v1"])

    general = True

    async def test_literal_reaches_native_decision(self):
        self.assertTrue(self.session.review_enabled)
        self.assertEqual(self.session.general_act, self.general)
        self.assertEqual(self.session.desktop.general, self.general)
        self.session.router.stream_plan = AsyncMock(side_effect=AssertionError("Unexpected planner"))
        for text in ("Canopy test", "password"):
            self.post("input.text.append", text="type " + text)
            await self.read("task.started")
            action = (await self.read("action.execute")).data
            self.assertEqual(action["kind"], "type")
            self.assertEqual(action["args"], {"text": text})
            self.assertFalse(action["cmd_id"].startswith("review-"))
            self.assertIsNone(self.session.review)
            self.post("ax.elements", active_app="com.apple.TextEdit", elements=[self.field], cmd_id=action["cmd_id"])
            self.post("action.result", cmd_id=action["cmd_id"], ok=False, verified=False,
                      message="You did not approve this step.", dispatch_certainty="not_sent")
            await self.status("failed")
            self.assertEqual((await self.read("budget.update")).data["calls"], 0)
        self.session.router.stream_plan.assert_not_awaited()


class LiteralDriveTests(LiteralBackgroundTests):
    options = dict(mode="drive", drive_consent=True, confirmations=True,
                   capabilities=["task.started", "capture.invalidation", "act.general.v1"])


class MissingCapabilityBackgroundTests(LiteralBackgroundTests):
    general = False
    options = dict(LiteralBackgroundTests.options, capabilities=["task.started", "capture.invalidation"])


class MissingCapabilityDriveTests(LiteralDriveTests):
    general = False
    options = dict(LiteralDriveTests.options, capabilities=["task.started", "capture.invalidation"])


class ExternalBackgroundTests(LiteralBackgroundTests):
    general = False
    options = dict(LiteralBackgroundTests.options, integration_mode="external_agent_uses_canopy")


class ExternalDriveTests(LiteralDriveTests):
    general = False
    options = dict(LiteralDriveTests.options, integration_mode="external_agent_uses_canopy")
