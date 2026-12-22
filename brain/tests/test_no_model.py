"""Disconnected operation must never invent a planner or attempt inference."""
import io
import unittest
from contextlib import redirect_stderr
from unittest.mock import patch

from canopy_brain.cli import main
from canopy_brain.egress.catalog import MODEL_CATALOG
from canopy_brain.protocol import ExecutionMode
from canopy_brain.providers import BudgetExceededError, ModelRouter, ProviderSpec, parse_provider_spec
from canopy_brain.server import BrainSession, CanopyBrainServer


class DisconnectedTests(unittest.IsolatedAsyncioTestCase):
    async def test_missing_model_blocks_before_planning(self):
        session, hello = CanopyBrainServer()._create({}, websocket=None)
        self.assertEqual(hello["providers"], [])
        self.assertEqual(hello["provider_error"], "no_model")
        for mode in ExecutionMode:
            session.mode = mode
            with patch("canopy_brain.server.run_live_plan") as live, patch.object(session.router, "stream_plan") as plan:
                out = await session.run_task("Describe this window")
                self.assertEqual(out["task"]["status"], "blocked")
                self.assertEqual(out["provider_error"], "no_model")
                self.assertEqual(out["budget"]["calls"], 0)
                self.assertEqual(out["results"], [])
                live.assert_not_called()
                plan.assert_not_called()

    async def test_direct_commands_keep_local_route(self):
        session = BrainSession(providers=[], mode=ExecutionMode.DRY_RUN)
        for text in ("type hello", "press cmd+a", "scroll down", "open Calculator"):
            with self.subTest(text=text):
                out = await session.run_task(text)
                self.assertEqual(out["route"], "instant")
                self.assertTrue(out["results"])
                self.assertEqual(session.budget.calls, 0)

    def test_no_scripted_provider_in_catalog_cli_or_factory(self):
        self.assertNotIn("fake", {entry.vendor for entry in MODEL_CATALOG})
        with self.assertRaises(ValueError):
            ModelRouter([ProviderSpec("fake", "directory")])
        for args in (["demo"], ["serve", "--provider", "ollama:local, Fake:demo"]):
            with redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as exc:
                main(args)
            self.assertEqual(exc.exception.code, 2)

    async def test_unknown_model_on_known_vendor_stops_before_send(self):
        router = ModelRouter([parse_provider_spec("openai:unknown-model")])
        with patch.object(router.adapters[0], "stream_lines") as send:
            with self.assertRaisesRegex(BudgetExceededError, "cost unknown"):
                await router.stream_plan(prompt="test")
            send.assert_not_called()
        self.assertEqual(router.budget.report()["cost_basis"], "unknown")
