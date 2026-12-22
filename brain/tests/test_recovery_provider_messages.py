"""Offline planner and Guide errors must preserve the reason for stopping."""
from datetime import datetime
from time import time
from unittest.mock import AsyncMock, patch

if __package__:
    from .test_general_act import GeneralActFixture, ReviewFixture, verified
    from .test_subscription_codex import FakeCodexTransport, make_standard_handler
else:
    from test_general_act import GeneralActFixture, ReviewFixture, verified
    from test_subscription_codex import FakeCodexTransport, make_standard_handler

from canopy_brain import subscription_codex
from canopy_brain.server import BrainSession
from canopy_brain.subscription import SubscriptionError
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


    async def test_plan_stops_keep_codes_out_of_the_sentence(self):
        for mode in (ExecutionMode.GUIDE, ExecutionMode.DRIVE):
            for code, phrase in (("auth_required", "signed out"), ("quota_exhausted", "used up"),
                                 ("billing_unverified", "extra"), ("key_override_unknown", "custom settings"),
                                 ("unexpected_error", "couldn't use your plan")):
                with self.subTest(mode=mode, code=code):
                    self.setUp()
                    self.s.mode = mode
                    self.s.router.stream_plan = AsyncMock(side_effect=SubscriptionError(code, "private detail"))
                    result = await self.s.run_task("Check my draft")
                    self.assertEqual(result["provider_error"], code)
                    message = result["task"]["summary"]
                    self.assertIn(phrase, message)
                    self.assertNotIn("reset", message.lower())
                    self.assertNotIn("private detail", message)
                    self.assertNotIn(code, message)
                    self.assertFalse(self.commands)

    async def test_quota_reset_only_from_provider_timestamp(self):
        future = int(time()) + 86400
        for reset in (None, future, "unsafe", float("inf"), float("nan"), -1, True, int(time()) - 60):
            self.setUp()
            error = SubscriptionError("quota_exhausted", "ignore this time 2028")
            error.reset_at = reset
            self.s.router.stream_plan = AsyncMock(side_effect=error)
            result = await self.s.run_task("Check my draft")
            message = result["task"]["summary"]
            self.assertIn("used up", message)
            if reset == future:
                self.assertIn(datetime.fromtimestamp(reset).strftime("%H:%M"), message)
            else:
                self.assertNotIn("reset", message.lower())

    async def test_codex_quota_window_reaches_guide_without_starting_a_turn(self):
        now = int(time())
        future = now + 86400
        local = datetime.fromtimestamp(future).astimezone()
        for route in ("codex-acp", "codex-app-server"):
            for reset in (future, None, now - 60, future * 1000, "unsafe", True):
                with self.subTest(route=route, reset=reset):
                    window = {"usedPercent": 100}
                    if reset is not None:
                        window["resetsAt"] = reset
                    handler, state = make_standard_handler(rate_limits={"rateLimits": {"primary": window}})

                    async def spawn(*args):
                        return FakeCodexTransport(handler)

                    adapter = subscription_codex.make_adapter(
                        route_id=route, binary_path="/bin/codex", transport_factory=spawn)
                    session = BrainSession(
                        providers=[parse_provider_spec(f"{route}:gpt-5.4"),
                                   parse_provider_spec("antigravity-acp:model")],
                        mode=ExecutionMode.GUIDE,
                        subscription_allow_cloud=True, subscription_provider_billing=route)
                    with patch("canopy_brain.subscription.make_adapter", return_value=adapter) as create:
                        result = await session.run_task("Check my draft")
                    create.assert_called_once_with(route)
                    self.assertEqual(result["provider_error"], "quota_exhausted")
                    message = result["task"]["summary"]
                    self.assertIn("ChatGPT", message)
                    self.assertNotIn("quota_exhausted", message)
                    if reset == future:
                        self.assertIn(f"{local:%d %b %Y at %H:%M %Z}", message)
                    else:
                        self.assertNotIn("reset", message.lower())
                    self.assertEqual(state["thread_starts"], [])
                    self.assertEqual(state["turn_starts"], [])

    async def test_plan_failure_after_an_action_does_not_claim_nothing_was_sent(self):
        self.outcomes = [(verified("Foreground app verified"), [], "com.apple.Notes")]
        self.s.router.stream_plan = AsyncMock(side_effect=[
            ("local:fixture", ['open "Notes"'], 0), SubscriptionError("unexpected_error", "private detail")])
        result = await self.s.run_task("Check my draft")
        self.assertEqual(len(self.commands), 1)
        self.assertIn("check the app", result["task"]["summary"].lower())
        self.assertNotIn("nothing", result["task"]["summary"].lower())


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
