"""Offline planner and Guide errors must preserve the reason for stopping."""
from unittest.mock import AsyncMock

if __package__:
    from .test_general_act import GeneralActFixture, ReviewFixture
else:
    from test_general_act import GeneralActFixture, ReviewFixture

from canopy_brain.protocol import ExecutionMode
from canopy_brain.providers import (BudgetExceededError, ModelRouter, ModelUnavailableError,
                                    PriceUnknownError, parse_provider_spec)
from canopy_brain.realtime.hints import HINTS_CAPABILITY, MEDIA_HINTS_UNAVAILABLE


class ProviderMessages(GeneralActFixture):
    async def test_admission_before_any_send(self):
        for spec, code, message in (
            ("openai:gpt-5", "model_unavailable", "Choose a new model"),
            ("openai:unknown-model", "price_unknown", "price"),
            (None, "no_model", "Connect a model"),
        ):
            with self.subTest(spec=spec):
                self.setUp()
                self.s.router = ModelRouter([parse_provider_spec(spec)] if spec else [])
                self.s.router.stream_plan = AsyncMock()
                result = await self.s.run_task("Check my draft")
                self.assertEqual(result["provider_error"], code)
                self.assertIn(message, result["task"]["summary"])
                self.s.router.stream_plan.assert_not_awaited()
                self.assertFalse(self.commands)

    async def test_planner_stops_keep_distinct_reasons(self):
        for mode in ExecutionMode:
            for error, code, message in (
                (ModelUnavailableError(), "model_unavailable", "Choose a new model"),
                (PriceUnknownError(), "price_unknown", "price"),
                (BudgetExceededError("private provider detail"), "limit_reached", "spend limit"),
                (BudgetExceededError("Session token cap reached"), "limit_reached", "token limit"),
            ):
                with self.subTest(mode=mode, code=code):
                    self.setUp()
                    self.s.mode = mode
                    self.s.router.stream_plan = AsyncMock(side_effect=error)
                    result = await self.s.run_task("Check my draft")
                    self.assertEqual(result["task"]["status"], "blocked")
                    self.assertEqual(result["provider_error"], code)
                    self.assertIn(message, result["task"]["summary"])
                    self.assertNotIn("private provider detail", str(result))
                    self.assertFalse(self.commands)


class GuideMessages(ReviewFixture):
    options = dict(mode="guide", capabilities=[HINTS_CAPABILITY, "task.started"])

    async def test_media_unavailable_suggests_written_guide(self):
        self.post("realtime.hints.start")
        result = (await self.read("realtime.error")).data
        self.assertEqual(result["code"], "hints_unavailable")
        self.assertEqual(result["message"], MEDIA_HINTS_UNAVAILABLE)

    async def test_local_only_keeps_restriction(self):
        self.session.local_only = True
        self.post("realtime.hints.start")
        result = (await self.read("realtime.error")).data
        self.assertEqual(result["code"], "hints_unavailable")
        self.assertNotEqual(result["message"], MEDIA_HINTS_UNAVAILABLE)

    async def test_outer_handler_uses_safe_provider_reason(self):
        self.session.run_task = AsyncMock(side_effect=ModelUnavailableError())
        self.post("input.text.append", text="Check my draft")
        await self.read("task.started")
        result = (await self.read("task.updated")).data
        self.assertEqual(result["provider_error"], "model_unavailable")
        self.assertEqual(result["task"]["status"], "blocked")
