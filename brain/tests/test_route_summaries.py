"""Offline acceptance at the user-facing task and provider transport boundaries."""
import os
import time
import unittest
from unittest.mock import AsyncMock, patch

import httpx

from canopy_brain.protocol import ExecutionMode
from canopy_brain.providers import ModelRouter, parse_provider_spec
from canopy_brain.server import BrainSession

if __package__:
    from .test_provider_streaming import Body, delta
    from .test_subscription_runtime import PRIMARY, SPECS, adapter
else:
    from test_provider_streaming import Body, delta
    from test_subscription_runtime import PRIMARY, SPECS, adapter


class RouteSummaries(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.enterContext(patch.dict(os.environ, {}, clear=True))
        self.session = BrainSession(mode=ExecutionMode.DRIVE, drive_consent=True)
        self.session.active_app = "com.apple.TextEdit"
        self.session.update_elements([])
        self.session.desktop = AsyncMock()

    async def run_request(self):
        start = time.monotonic_ns()
        result = await self.session.run_task("Describe the layout and explain the visible choices")
        task = result["task"]
        print(self._testMethodName, task["status"], task["summary"], (time.monotonic_ns()-start)/1e6)
        self.session.desktop.execute.assert_not_awaited()
        return task

    async def test_text_only_endpoint(self):
        primary = adapter(PRIMARY)
        self.session.screen_authorized = True
        self.session.frame_observation = self.session.observation_id
        self.session.latest_frame_jpeg = b"fixture-jpeg"
        with patch("canopy_brain.subscription.make_adapter", return_value=primary):
            self.session.router = ModelRouter(SPECS, subscription_allow_cloud=True,
                                              subscription_allow_fallback=True)
            task = await self.run_request()
        primary.discover.assert_awaited_once()
        primary.complete.assert_not_awaited()
        self.assertEqual(task["status"], "blocked")
        self.assertIn("image-capable", task["summary"])

    async def test_fallback_after_partial_output(self):
        hosts = []

        def handle(request):
            hosts.append(request.url.host)
            return httpx.Response(200, stream=Body(delta("click #"), httpx.ReadError("fixture")))

        self.session.router = ModelRouter(
            [parse_provider_spec("openai:gpt-6.2-sol"), parse_provider_spec("anthropic:claude-sonnet-5-6")],
            transport=httpx.MockTransport(handle))
        task = await self.run_request()
        self.assertEqual(len(hosts), 1)
        self.assertEqual(task["status"], "failed")
        self.assertIn("reply was cut off", task["summary"])
        self.assertIn("Nothing more was sent", task["summary"])
        self.assertIn("Check the app before retrying", task["summary"])

    async def test_model_and_price_blocks_are_not_budget_caps(self):
        for spec, reason in (("openai:gpt-5", "no longer available"), ("openai:new", "cost unknown")):
            with self.subTest(spec=spec):
                self.session.router = ModelRouter([parse_provider_spec(spec)])
                task = await self.run_request()
                self.assertEqual(task["status"], "blocked")
                self.assertIn(reason, task["summary"])
